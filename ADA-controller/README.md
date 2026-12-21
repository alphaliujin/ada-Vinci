# ADA-controller

ADA-controller 是 ada Vinci 项目面向 macOS 的原生控制端（macOS 14+，SwiftUI，
Universal 二进制）。它通过 ada-relay 监控被控机器状态，并在应用内以子进程方式
驱动智能体：用户用自然语言对话，智能体经由随包的 `ada-mcp` helper
调用 11 个远程工具（exec / 文件 / 进程 / 系统信息 / Windows 保持唤醒），也可以使用本机工具，
本机工具的权限确认由原生 sheet 把关。

- 多智能体：新建会话时在 **Claude** 与 **Hermes** 中二选一（默认取设置 → 智能体 →
  默认智能体）；选择写入会话转录并在侧栏与界面标识。Claude 会话驱动 Claude Code CLI
  （stream-json）；Hermes 会话驱动本机 `hermes-acp`（ACP stdio JSON-RPC，需安装
  Hermes Agent；可在设置 → 智能体配置路径或「自动检测」）。Hermes 会话与 Claude 会话
  一样支持绑定被控机器：随包 `ada-mcp` helper 作为 stdio MCP server 传给
  `session/new` / `session/resume`，机器白名单与直连审批逻辑共用。
- 远程工具逐次确认：开启后 Claude 会话经 CLI 的 `can_use_tool` 确认；Hermes 会话由
  helper 配置的 `requireRelayApproval` 经同一审批 socket 在 App 内逐次确认，未批准不触达 relay。

- 连接：App 自己维持一条 relay client 连接（状态监控与机器探活）。
- 会话：`claude` 子进程使用 `--print --input-format stream-json
  --output-format stream-json` 常驻，stdin 写入用户轮次，stdout 逐行读取事件。
- 会话管理：历史会话可随时打开并 `--resume` 恢复；侧栏右键或聊天页工具栏可删除
  会话（二次确认后删除转录文件与该会话的 MCP 配置，不可恢复）。
- 任务控制：输入区停止按钮、聊天页「终止任务」与「对话」菜单的「停止生成」（⌘.）/
  「终止任务」（⇧⌘.）都只中断当前轮次（stdio 控制协议 interrupt），会话与
  `claude` 子进程保持运行，可继续发送；不会结束会话。
- 会话绑定：新建会话可选择一个或多个被控主机；不选择或未配置机器时为本机会话。
  绑定写入会话转录，侧栏与窗口副标题展示；本机会话不加载 ada MCP，绑定会话的
  helper 只接受绑定列表内的 `machine`。
- 远程工具：随包 helper `Contents/Helpers/ada-mcp` 是 stdio MCP server，
  Claude 通过 `--mcp-config` 加载；helper 自己再维持一条独立的 relay 连接执行工具调用。
- 直连机器：侧栏「直连被控机」可用 SSH 直连 Linux/macOS 主机，状态与工具调用都
  不经过 relay；读取类操作（file_read / file_list / file_stat / process_list /
  system_info）直接放行，其余操作（exec、写入/编辑/删除、结束进程）在 App 内
  逐次确认（审批界面用一句中文说明这次操作会做什么），helper 不持有 SSH 凭据。
  `system_keep_awake` 仅 Windows agent 支持，直连 SSH（Linux/macOS）调用会返回
  明确的不支持错误。
  侧栏机器行右键可「重新连接」（直连会清除暂停并立即探活）或「删除机器」
  （直连同时清理钥匙串密码与主机密钥；中继机器从清单移除）。
- 权限：控制端固定以 `bypassPermissions` 启动 Claude CLI（本机工具全部自动放行）；
  直连机器仅执行/写入/删除类操作需要确认，超时/撤回按拒绝处理。
- 中文界面：系统提示要求模型用简体中文回复（含思考过程）；界面上的工具名、日志
  级别、轮次结果等也都映射为中文。

## 架构

```
┌───────────────────────── ADA-controller.app（macOS 14+）─────────────────────────┐
│ AdaControllerApp       App 入口 / 菜单（⌘N 新建、⌘, 设置、⌘. 停止、⌘R 刷新）      │
│ AdaControllerUI        SwiftUI 视图 + AppState / ChatController                   │
│ AdaControllerCore      模型 / 服务 / 工具类 / MCP                                 │
│   ├─ RelayMonitorService ──► RelayConnection ─────► relay (wss) ────────────┐    │
│   ├─ ClaudeProcessService ──► claude 子进程（stream-json + stdio 控制协议）  │    │
│   │    └─ ControlChannel（can_use_tool 权限 / interrupt / set_model）       │    │
│   ├─ HermesProcessService ──► hermes-acp 子进程（ACP JSON-RPC 2.0 NDJSON）  │    │
│   │    └─ HermesACPClient（session/update、request_permission 等）          │    │
│   ├─ PermissionCoordinator（一次一个权限 sheet，fail closed）                │    │
│   └─ MCPConfigBuilder / ClaudeArgumentsBuilder / ClaudeBinaryLocator         │    │
│ Contents/Helpers/ada-mcp ──► 独立 relay 连接 ──► 11 个远程工具               │    │
└─────────────────────────────────────────────────────────────────────────────┼────┘
                                                                              ▼
                                             relay.zaowu.team ──► 被控 agent（win-pc 等）
```

两条 relay 连接是刻意设计：App 的监控连接不被远程工具的长命令阻塞；helper 的
连接随 `claude` 进程生灭，崩溃相互隔离。直连机器不使用这两条 relay 连接：App
独立探活；聊天发起的直连工具经会话级 Unix socket 回到 App：读取类直接执行，
其余由用户逐次批准后由 App 通过系统 SSH 执行（helper 只做转发与等待）。协议层复用仓库内 `../AdaCore`
Swift Package（AdaProtocol / AdaTransport / AdaClient）。

## 目录结构

```
ADA-controller/
├── project.yml                  # XcodeGen 工程定义（.xcodeproj 由 xcodegen 生成，不入库）
├── README.md
├── .gitignore
├── Sources/
│   ├── AdaControllerApp/        # @main、WindowGroup/Settings、菜单、Info.plist、Assets.xcassets
│   ├── AdaControllerUI/         # SwiftUI 视图 + 视图模型
│   │   ├── AppState.swift       # 应用级装配与状态（配置/监控/会话/权限/日志）
│   │   ├── ChatController.swift # 单个活跃会话的归约、流式状态与转录落盘
│   │   ├── Settings/            # 一般 / 机器 / 高级设置页
│   │   ├── Theme/               # 视图修饰器
│   │   └── Views/               # 主窗口、侧栏、聊天、输入区、工具卡片、权限 sheet 等
│   ├── AdaControllerCore/
│   │   ├── Models/              # AppConfig、ChatModels、ClaudeEvent、MonitorModels
│   │   ├── Services/            # relay 监控、Claude 进程、控制通道、权限、配置、
│   │   │                        # 密钥、会话转录、日志、MCP 配置、CLI 定位
│   │   ├── MCP/                 # MCPServer、ToolCatalog（11 个工具）、MCPHelperConfig
│   │   └── Utilities/           # ProcessRunner、JSONLineCodec、路径、格式化、密钥掩码
│   └── ada-mcp/                 # 随包 stdio MCP helper（嵌入 Contents/Helpers/ada-mcp）
│   └── ada-ssh-askpass/         # 随包 SSH askpass helper（密码只经 0600 FIFO）
├── Tests/AdaControllerCoreTests/ # 核心层单元测试（288 个）
├── Tests/AdaControllerUITests/   # 直连登录/失败/取消/密钥变化/设置保存 UI 测试（5 个）
└── scripts/
    ├── make-icon.swift          # 生成占位 AppIcon PNG
    ├── build.sh                 # 本地 Debug 构建 + 签名校验
    ├── release.sh               # Universal Release 归档、签名、导出、打包
    ├── notarize.sh              # 公证（notarytool）→ 装订 → Gatekeeper 复核
    └── verify-app.sh            # 发布产物结构与签名校验
```

生成或本地产物（均已在 `.gitignore` 中忽略，不入库）：
`ADA-controller.xcodeproj/`、`ADA-controller/build/`、仓库根 `build/`、仓库根 `dist/`。

## 模块说明

| 位置 | 职责 |
| --- | --- |
| `Sources/AdaControllerApp` | 应用生命周期：`@main`、主窗口（`MainWindowView`）、设置窗口（⌘,）、菜单命令；`Info.plist` 与 Asset Catalog。 |
| `Sources/AdaControllerUI` | 全部视图与视图模型：`AppState` 装配核心服务，`ChatController` 把进程事件归约为消息/流式文本/工具进度/状态；视图不直接触碰进程或网络。 |
| `AdaControllerCore/Models` | 纯值类型（`Codable` + `Sendable`）：配置、会话消息、Claude 事件、监控快照。 |
| `AdaControllerCore/Services` | relay 连接与 15 秒周期探活、Claude 子进程生命周期、stdio 控制通道、权限串行协调、配置/密钥/转录/日志存储、MCP 配置生成、CLI 定位与启动参数组装。 |
| `AdaControllerCore/MCP` | `MCPServer`（NDJSON JSON-RPC，跨机器并行、有界队列）、`ToolCatalog`（11 个工具，均含必填 `machine` 参数；`system_keep_awake` 仅 Windows agent 支持）、helper 配置加载。 |
| `AdaControllerCore/Utilities` | `ProcessRunner`（超时/终止兜底）、行切分、`AppPaths`、格式化、`ClaudeEnvironment`（剔除嵌套会话变量）、`SecretMasker`（日志全局掩码）。 |
| `Sources/ada-mcp` | helper 入口：`ada-mcp --config <path>`，stdout 只写 MCP 协议行，日志/错误走 stderr；缺参数或配置非法退出码 2，运行期错误退出 1，stdin EOF 退出 0。 |
| `../AdaCore` | 仓库内 Swift Package：AdaProtocol / AdaTransport / AdaClient，relay 协议实现。 |

## Assets 说明（占位 AppIcon）

`Sources/AdaControllerApp/Assets.xcassets/AppIcon.appiconset/` 中的 PNG 是占位图标，
由 `scripts/make-icon.swift` 使用 AppKit/CoreGraphics 绘制生成（16/32/64/128/256/512/1024），
`Contents.json` 已入库，构建时会被编译成 `AppIcon.icns` 并写入 `CFBundleIconName`。

需要更换正式图标时，用设计稿导出的同尺寸 PNG 覆盖 `icon_*.png`（保持文件名与
`Contents.json` 不变），或修改 `make-icon.swift` 后重新运行：

```bash
cd ADA-controller
swift scripts/make-icon.swift
```

## 首次运行与配置

前置条件：

1. 一台可用的 ada-relay（默认 `wss://relay.zaowu.team`）以及一个 relay **client token**。
2. 被控机器上已运行 ada Vinci agent，并知道它的路由名（通常为主机名，如 `win-pc`）。
3. 本机已安装 Claude Code CLI（`claude`），并已完成登录或准备 `ANTHROPIC_API_KEY`；
   如要使用 Hermes 会话，还需安装 Hermes Agent（提供 `hermes-acp`，设置 → 智能体可自动检测路径）。

步骤：

1. **打开 App**。ad-hoc 自构建版本首次打开可能被 Gatekeeper 拦截，处理方式见下文
   「Gatekeeper 与自构建产物」。
2. **填写 relay**（⌘, → 一般）：relay 地址（`ws://` 或 `wss://`）与客户端令牌。
   若 relay 使用 `auth.mode: app_token`，先在 relay 管理面「控制端令牌」生成一个
   令牌再粘贴到这里；`static` 模式则填写服务器配置里的 `client_token`。
   令牌常驻系统钥匙串（service `com.ada-vinci.ADA-controller`，account
   `client-token`），不会写入 `config.json`、日志或界面明文；会话启动时会写入
   权限 0600 的 helper 运行配置供随包 helper 使用（见下文数据目录）。可用
   「测试连接」验证。
3. **导入既有配置**（设置 → 机器）：可以手动添加机器，也可以点
   「从 AdaLocal 导入」（读取 `~/Library/Application Support/AdaLocal/config.json`，
   取 relayURL / machines / clientToken）或「从 ada-vinci 凭据文件导入」（读取
   `~/.config/ada-vinci/relay-credentials.txt`，只取 `client_token`，忽略 admin /
   machine token）。导入结果先填入草稿，点「保存」后才持久化。
4. **机器清单**：保存后监控会每 15 秒主动探活；⌘R 可立即刷新。路由名必须与
   agent 上报的主机名一致，否则会显示离线。
   **自动发现**：relay 上在线的被控机会被自动列出（侧栏带「自动」标签，可直接
   用于新建会话），无需手工加入机器清单；手工配置的机器即使离线也会保留显示。
5. **Claude CLI**：设置 → 一般里点「自动检测」定位 `claude`（搜索 PATH、常见安装
   路径、登录 shell）；也可填写显式路径。「检查登录状态」运行 `claude auth status`。
   未登录时可在终端运行 `claude` 完成登录，或在设置 → 高级里配置
   `ANTHROPIC_API_KEY` 等环境变量（值只进钥匙串，`config.json` 仅记录键名）。
6. **权限**：控制端默认使用 `bypassPermissions`：本机工具全部自动放行、不再
   弹出确认；直连机器的读取类工具也直接执行，执行/写入/删除类操作仍会在 App 内
   逐次确认。高级设置开启「远程工具调用需逐次确认」后改用 `manual`，`mcp__ada__*`
   远程工具会经 stdio 控制通道弹出权限确认（本机工具也按 CLI 权限规则询问）。
   请仅在受控环境中使用。默认继承 `~/.claude` 用户配置，详见「安全模型」。
7. **智能体**：设置 → 智能体 选择后台 Claude 使用的自定义 agent。列表扫描
   `~/.claude/agents` 与工作区 `.claude/agents` 下的 `.md` 定义（只读取
   frontmatter 的 name/description，同名时工作区优先）；保存后以
   `--agent <name>` 用于之后的新会话，不指定时使用 CLI/用户配置的默认 agent。
8. **工作目录**：Claude 会话默认在
   `~/Library/Application Support/ADA-controller/workspace` 下运行，可在设置中改。
9. **直连被控机**：侧栏 relay 卡片下方的「直连被控机」按钮打开 SSH 登录表单，
   填写名称/主机/端口/用户名与认证方式（系统 SSH 或密码）。验证成功后机器加入
   「被控机器」并标注「直连」；不经过 relay，也不需要 relay token。首次连接会
   展示主机指纹，确认后才写入应用自有的 `ssh/known_hosts`；指纹变化会拒绝连接，
   但会重新展示新指纹供用户核对，确认后可替换旧记录。删除直连机器也会清除其
   主机密钥记录。密码只进钥匙串；会话中的读取类工具直接执行，其余操作弹出
   「允许这一次 / 拒绝」审批。

### 会话与被控主机绑定

- **新建**：已配置机器时，⌘N 或侧栏「+」会先弹出主机选择框，可多选；不勾选任何
  机器 = 本机会话。尚未配置机器时直接创建本机会话，不弹空选择框。
- **固定**：绑定在创建时写入会话转录，之后打开/恢复该会话沿用原绑定；当前界面不
  提供中途改绑。侧栏会话第二行显示「本机」或主机列表，窗口副标题显示同样信息。
- **本机会话**：`--mcp-config` 只声明空 `mcpServers`，不启动 `ada-mcp`，也不传
  `--allowedTools`；系统提示明确禁止远程操作。因此应用内的 ada 远端工具不存在。
- **绑定会话**：helper 配置与系统提示只包含绑定主机；`MCPServer` 在 JSON-RPC
  参数校验阶段拒绝列表外的 `machine`，调用不会到达 router 或被控主机；输入区的
  「关注机器」菜单也只列出绑定主机。
- **路径判定**：会话启动时先解析每台绑定主机走哪条路径：转录里有直连 UUID
  的按 UUID 固定到直连；没有记录的绑定名按当前配置判断——同名直连机器存在则
  走直连（使用其当前 UUID），否则走中继。判定结果决定 helper 的 relay 机器
  清单、直连审批通道与系统提示。
- **旧会话**：升级前转录没有 `boundMachines` 字段，解码时按本机会话处理，不会
  因缺字段默认获得远端权限。没有 `directBindings` 的旧绑定按上面的路径判定
  处理；新转录显式保存直连 UUID，删除/同名重建都不会误连到另一台机器。
- **直连与 relay 混合**：同一会话可同时绑定两类主机。只有 relay 名字要求
  relay token；直连名字按 UUID 固定，不因删除或同名新机器而改变目标。
- **边界说明**：以上约束针对应用的 ada 远程工具通道。Claude 仍保留本机工具能力
  （例如本机 Bash），本机会话的「不能操作远端」不是网络级隔离；需要更强隔离时
  应结合本机权限策略或沙箱。

应用数据目录（首次启动自动创建，权限 0700；文件 0600）：

```
~/Library/Application Support/ADA-controller/
├── config.json      # 非敏感配置（环境变量只存键名）
├── sessions/        # <uuid>.json 会话转录，可恢复
├── workspace/       # 默认会话工作目录
├── mcp/             # <session>/ 下的 helper 与 MCP 运行配置（helper 配置含 token，0600）
└── logs.ndjson      # 掩码后的结构化日志（设置 → 高级可查看/导出）
```

## 构建

需要 Xcode（Swift 5 语言模式）与 [XcodeGen](https://github.com/yonaskolb/XcodeGen)
2.45.x（`brew install xcodegen`）。

```bash
cd ADA-controller
xcodegen generate
xcodebuild -project ADA-controller.xcodeproj -scheme AdaControllerApp \
  -configuration Debug -derivedDataPath ../build/ada-controller build
```

或直接运行脚本（生成工程、Debug 构建、校验签名）：

```bash
cd ADA-controller
./scripts/build.sh
# 产物：../build/ada-controller/Build/Products/Debug/ADA-controller.app
```

## 测试

```bash
cd ADA-controller
xcodegen generate
xcodebuild -project ADA-controller.xcodeproj -scheme AdaControllerApp \
  -configuration Debug -derivedDataPath ../build/ada-controller test
```

当前共 288 个核心层单元测试（模型、配置/密钥、relay 监控与路由、进程生命周期、
控制通道与权限、事件归约、MCP server 与 helper、直连审批/通道/10 工具契约、
转录/日志、格式化等）与 5 个 UI 测试（直连登录成功入列、失败不入列、验证中取消不落盘、
主机密钥变化后确认替换、旧设置草稿保存不吞直连机器）。

## 发布（Universal Release）

```bash
cd ADA-controller
./scripts/release.sh
```

脚本行为：

1. `xcodegen generate`；
2. `xcodebuild archive`：Release、`ARCHS="arm64 x86_64"`、`ONLY_ACTIVE_ARCH=NO`；
3. 签名：
   - 未设置 `DEVELOPER_ID`：保留归档中的 ad-hoc 签名，并明确提示「无法公证，
     仅限自用/内部分发」；
   - 设置 `DEVELOPER_ID`（钥匙串中的 Developer ID Application 身份，例如
     `"Developer ID Application: Your Name (TEAMID)"`）：先用同一身份、硬化运行时
     （`--options runtime`）与时间戳重签嵌套的 `ada-mcp`，再重签 App，然后用
     `ExportOptions.plist`（`method=developer-id`）导出；导出产物会再次按
     helper → App 顺序重签并断言 runtime，避免导出环节丢失签名选项；
4. 输出：
   - `../dist/ADA-controller.app`
   - `../dist/ADA-controller-<version>-universal.zip`
     （`ditto -c -k --sequesterRsrc --keepParent`，版本取自
     `CFBundleShortVersionString`）；
5. 校验 App 与 helper 的 `lipo -archs` 同时包含 `arm64` 与 `x86_64`，否则失败退出。

Developer ID 发布示例：

```bash
cd ADA-controller
DEVELOPER_ID="Developer ID Application: Your Name (TEAMID)" ./scripts/release.sh
```

Developer ID 路径要求钥匙串中已安装对应证书，并且能访问 Apple 时间戳服务器。
最后可用校验脚本复核产物：

```bash
./scripts/verify-app.sh ../dist/ADA-controller.app
```

`verify-app.sh` 检查：包与主可执行文件、helper 存在且可执行、App/helper 双架构、
`CFBundleIdentifier` 为 `com.ada-vinci.ADA-controller`、`LSMinimumSystemVersion`
以 `14.` 开头、`codesign --verify --deep --strict`；签名来自 Developer ID 时还会
检查主程序与 helper 的 hardened runtime 并运行 `spctl --assess -vv`；ad-hoc 产物
会明确报告 `ad-hoc (not notarized)`。任一检查失败则退出码为 1。

## 公证（Notarization）

公证只对 Developer ID 签名的产物有意义；先完成上一节，再任选一种凭据方式。

### 方式 A：钥匙串配置（app-specific password）

1. 在 [appleid.apple.com](https://appleid.apple.com) 生成 app-specific password；
2. 保存 notarytool 凭据（只需一次）：

```bash
xcrun notarytool store-credentials ADA-notary \
  --apple-id "you@example.com" \
  --team-id "TEAMID" \
  --password "xxxx-xxxx-xxxx-xxxx"
```

3. 提交并装订：

```bash
cd ADA-controller
./scripts/notarize.sh --keychain-profile ADA-notary
```

### 方式 B：App Store Connect API 密钥（.p8）

在 App Store Connect → Users and Access → Integrations（App Store Connect API）
创建密钥，下载一次性的 `AuthKey_<KEYID>.p8`，记下 Key ID 与 Issuer ID：

```bash
cd ADA-controller
NOTARY_KEY_ID="<KEYID>" \
NOTARY_ISSUER_ID="<ISSUER-UUID>" \
NOTARY_KEY_PATH="/path/to/AuthKey_<KEYID>.p8" \
./scripts/notarize.sh
```

脚本默认公证 `../dist/ADA-controller-<version>-universal.zip`，也接受显式的
zip 或 `.app` 路径。流程：`xcrun notarytool submit --wait` → `stapler staple`
装订到同目录的 `ADA-controller.app`（传 `.app` 时会临时压缩提交）→
`stapler validate` → `spctl --assess -vv` → `codesign --verify --deep --strict`。
未提供任何凭据时脚本打印用法并以退出码 2 结束，不会假装已公证。

## Gatekeeper 与自构建产物

ad-hoc 签名的自构建 App 没有公证，复制到其他 Mac 后 Gatekeeper 可能提示
「无法验证开发者」或「已损坏」。仅对**你自己构建**的产物，可以：

- 在 Finder 中右键 App →「打开」，确认一次即可；或
- 移除隔离属性：

```bash
xattr -dr com.apple.quarantine "/Applications/ADA-controller.app"
```

安全提示：`xattr -dr com.apple.quarantine` 会绕过 Gatekeeper 检查，**只允许**
对自己构建或完全信任的二进制使用；不要对来源不明的下载使用。正式分发应走
Developer ID 签名 + 公证。

## 安全模型

- **密钥只进钥匙串（helper 运行配置除外）**：relay client token 与额外环境变量的
  「值」保存在系统钥匙串（service `com.ada-vinci.ADA-controller`，accounts
  `client-token`、`claude-environment`）；`config.json` 只写环境变量的键名，从不写值。
  会话启动时会把 token 写入权限 0600 的 `mcp/<session>/helper-config.json`，
  供随包 helper 连接 relay 使用，绝不进入日志、界面明文或 `config.json`。
- **文件权限收紧**：应用数据目录 0700；`config.json`、会话转录、MCP/helper 配置
  均为 0600。`config.json` 若被放宽权限，加载会拒绝并提示 `chmod 600`。
- **中继传输**：relayURL 使用明文 `ws://`/`http://` 时只允许本机回环地址
  （localhost、127.0.0.1、::1）；远程 relay 必须使用 `wss://`/`https://`，
  避免 client token 明文过网。
- **直连审批通道**：会话级 Unix socket 位于 `/tmp`、权限 0600；服务端在 accept 后
  校验对端代码签名，只接受与本进程同一 Team ID 的随包 helper。无签名/ad-hoc
  开发构建没有 Team ID，此时退回 socket 文件权限边界，请仅在受控环境使用。
- **日志全局掩码**：日志、导出与 `logs.ndjson` 在入缓冲前经 `SecretMasker` 掩码，
  密钥不会以明文出现；helper 的错误消息与日志也从不包含 token。`logs.ndjson`
  达到 10 MiB 后轮转为 `logs.ndjson.1`（保留一份备份），不会无限增长。
- **fail closed 的权限**：权限询问超时（60 秒）、会话结束、请求撤回、未知
  control 消息一律按拒绝处理；控制通道的异常不会放行工具，也不会中断进程。
- **权限模式**：控制端默认以 `--permission-mode bypassPermissions` 启动 Claude CLI，
  本机工具全部自动放行；高级设置开启「远程工具调用需逐次确认」后改用 `manual`，
  `mcp__ada__*` 远程工具经 stdio 控制通道逐次批准。用户级
  `~/.claude/settings.json` 的 `permissions.defaultMode` 也被设为
  `bypassPermissions`，使终端里的 Claude CLI 使用同一模式。请仅在受控环境中使用。
- **继承 `~/.claude` 的披露**：默认开启「继承用户 Claude 配置」。此时用户
  `settings` 中已 allow 的工具规则与 hooks **会直接生效，不经过应用的权限 sheet**。
  需要完全由应用把关时，关闭「继承用户配置」进入隔离模式（不加载用户级插件、
  hooks 与 allow 规则；认证需由环境变量或 CLI 登录提供）。设置页对两种模式均有说明。
- **MCP 隔离**：`claude` 以 `--strict-mcp-config` 启动，只加载 App 生成的 `ada`
  server，不加载用户既有的 MCP 配置。
- **会话级机器授权**：绑定列表随会话转录持久化；本机会话使用空 `mcpServers` 且
  不启动 helper，绑定会话的 helper 在 `tools/call` 准入阶段拒绝列表外的
  `machine`。绑定在创建时固定；之后增删全局机器清单都不会改变已建会话的范围，
  要调整请新建会话。
- **网络面**：App 与 helper 都不监听 TCP 端口；只有 stdio 与出站 relay 连接。
  权限控制通道是 `claude` 子进程的私有管道，本地其他进程无法注入。
- **直连机器与逐次审批**：直连机器通过 SSH 直连，状态探活不经 relay。聊天发起的
  每个直连工具调用都经会话级 Unix domain socket（`/tmp/ada-approval-<session>.sock`，
  0600，结束后删除）提交给 App；读取类工具（file_read / file_list / file_stat /
  process_list / system_info）由 App 直接放行、不弹窗；其余工具展示目标、工具与
  完整参数，只有用户点「允许这一次」才执行，且一次批准只对应一个目标与一份不可变
  参数。拒绝、60 秒超时、会话切换、删除机器都会零执行。helper 不持有 SSH 密码，
  也不能自行批准。
- **直连凭据**：密码只存 Keychain，经 0600 FIFO 与随包 `ada-ssh-askpass` 交给
  系统 ssh；不进入 argv、环境变量、磁盘脚本、helper 配置、IPC、转录或日志。
  主机信任使用应用自有的 `ssh/known_hosts`（`StrictHostKeyChecking=yes`），
  后台探活不会新增信任。
- **进程启动**：所有进程调用走 `ProcessRunner` 与参数数组（不拼接 shell 字符串），
  带超时与强制终止兜底。
- **签名**：本地开发为 ad-hoc；正式发布使用 Developer ID + 硬化运行时 + 公证。

## 排障

| 现象 | 可能原因 | 处理 |
| --- | --- | --- |
| 启动提示找不到 `claude` / 会话无法开始 | CLI 未安装或不在 PATH 常见位置 | 安装 Claude Code CLI；设置 → 一般点「自动检测」或填写显式路径；确认 `claude --version` 可用 |
| 会话内横幅提示未登录（Not logged in） | CLI 未登录或凭据失效 | 终端运行 `claude` 登录；或在设置 → 高级配置 `ANTHROPIC_API_KEY`（值进钥匙串）；用「检查登录状态」复核 |
| relay 状态红色 / 401 | token 错误、过期或带空白；relay 地址协议不匹配 | 重新粘贴 client token（可先「清除」再保存）；确认 `ws://`/`wss://` 与 relay 部署一致；用「测试连接」验证 |
| 机器一直离线 | 路由名与 agent 主机名不一致；agent 未运行；relay 不可达 | 核对机器清单中的名字；确认被控 agent 在线；⌘R 刷新；检查 relay 状态与网络 |
| 对话开始后没有 ada 工具（或提示 MCP 启动失败） | helper 缺失/不可执行；helper 配置非法；CLI 未加载 MCP | 确认 App 包内 `Contents/Helpers/ada-mcp` 存在；重新用 `release.sh`/`build.sh` 构建；查看设置 → 高级日志与原始事件面板 |
| 本机工具没有弹权限框 | 权限模式为「自动接受编辑」/「完全放开」，或继承的用户规则已 allow | 切换为「询问」模式；如需应用完全把关可关闭「继承用户配置」 |
| 打开提示「已损坏」/「无法验证开发者」 | ad-hoc 签名且带隔离属性 | 见「Gatekeeper 与自构建产物」；仅限自构建产物 |
| 子进程崩溃或 UI 停在已结束 | CLI 异常退出 | 界面会显示 stopped/failed；点击侧栏原会话可直接重试；原始事件与日志可定位原因 |
| 发送后长时间无回复、看不到处理过程 | 模型 API 不可达（本地网关退出、ECONNREFUSED）或模型名未被 CLI 识别 | 界面会显示「模型 API 连接失败：…」；检查本地网关/网络/模型配置后重新发送 |
| 直连提示「主机密钥与已记录的指纹不一致」 | 旧版本把含空格的 known_hosts 路径直接放进 `-o`，被 ssh 截断；或主机确实更换了密钥 | 升级后重试；若确为密钥变化，按弹窗核对新指纹后点「更新指纹并连接」 |
| 直连机器显示离线，日志写「SSH 连接超时」 | 主机不可达，或旧版 sshd/密码认证响应慢（探活超时 20 秒；ConnectTimeout 10 秒） | 确认网络/VPN 与主机可达；点行内「重连」重试；控制台日志按 `direct-monitor` 分类可看到失败原因 |

> 直连始终支持密码认证：密码只存 Keychain，经 0600 FIFO 与随包
> `ada-ssh-askpass` 交给系统 ssh；探活与工具调用都不会改用密钥认证。

## 已知限制（v1）

- **没有远程命令的实时 stdout**：远程 `exec` 要等命令完成后一次性返回结果；
  界面只显示工具运行时长，不是逐行流式输出。
- **没有端口转发管理界面**：需要端口转发时使用 AdaLocal 等既有工具。
- **同一时刻只有一个活跃会话**：历史会话可任意打开并用 `--resume` 恢复，但不能并行
  运行多个会话。
- **宿主协议依赖 CLI 版本**：会话依赖 Claude Code 的 stream-json / stdio 控制协议
  （设计阶段按 CLI 2.1.296 实测）。CLI 升级若改变协议，应用可能无法解析事件或
  控制请求，此时可降级 CLI 或等待适配。
- 不做跨 relay 的机器发现（只发现当前 relay 上在线的被控机）；不上架 Mac App Store，
  不使用 App Sandbox（需要 spawn 子进程与任意网络访问）。
- **直连仅支持 Linux/macOS**：Windows OpenSSH 会在连接测试阶段报「暂不支持」。
- **写入类直连工具需要 App 在场**：exec、写入/编辑/删除与结束进程都要在 App 内
  确认；无窗口或关闭审批界面时按拒绝处理（60 秒超时）。只读工具不受影响。
- **直连文件列表限制**：文件名含换行/制表符时 `file_list` 无法无歧义解析，会
  明确拒绝而不是猜测；`process_list` 的 CPU% 是 `ps` 瞬时值，与 agent 的采样差
  语义略有不同。
- 直连每次调用新建 SSH 连接（无 ControlMaster）；超时/取消只保证终止本地 ssh，
  远端进程回收依赖 sshd，属尽力而为。
- 直连 exec 的退出码为 ssh 返回的 0–255；远端进程被信号终止时无法像 agent 一样
  表示为负值。
- UI 自动化覆盖直连登录/失败/取消/密钥变化/设置保存 5 条用例；真实 sudo/密码/审批与 CLI 端到端
  仍以人工验收为准。

## 手动验收清单

以下清单区分「本仓库自动化验证已覆盖」与「需要真机/真实凭据人工确认」。
最近一次自动化验证环境：macOS 27.2.1、Xcode 27.2、XcodeGen 2.45.4；
Debug 构建与测试于 2026-12-09 重跑（直连功能）；Release 检查来自 2026-12-07 的构建。

自动化验证（已通过）：

- [x] `xcodegen generate` 成功生成工程。
- [x] `xcodebuild ... test`：288 个核心层测试 + 5 个 UI 测试全部通过（0 failures）。
      覆盖直连配置/校验/Keychain 账户、登录验证与指纹确认、独立探活、审批门闩
      （拒绝/超时/重放/会话切换/删除机器均零执行）、本机 Unix socket 通道、
      11 个工具结果的 Linux/Darwin fixture（含 `system_keep_awake` 直连不支持错误），以及 MCP 对直连 exec 输出的渲染。
- [x] `./scripts/build.sh`：Debug 构建成功，ad-hoc 签名校验通过。
- [x] `./scripts/release.sh`：Release 归档成功，`ADA-controller`、`ada-mcp` 与
      `ada-ssh-askpass` 均含 `x86_64 arm64`；输出 `dist/ADA-controller.app` 与
      `dist/ADA-controller-0.1.0-universal.zip`（2026-12-07 构建，本次改动未重新打包）。
- [x] `./scripts/verify-app.sh ../dist/ADA-controller.app`：PASS（结构、helper、
      双架构、Info.plist、签名均通过；ad-hoc 未公证被如实标注）。
- [x] helper 冒烟：无参数与配置缺失均以退出码 2 结束并输出用法/原因。

人工验收（部分执行；未执行的项保持未验证）：

- [x] 本机会话启动参数不含 `--allowedTools`，`mcp-config.json` 为
      `{"mcpServers":{}}`，且不生成 helper 配置。
      （已验证：2026-12-08 Debug 实例检查真实进程参数与落盘文件。）
- [x] 真实 `ada-mcp` helper 在配置绑定 `win-pc` 时，对 `imac` 的 `tools/call`
      返回 `-32602` 并在准入阶段拒绝，不触达 relay/router。
      （已验证：2026-12-08 直接向 Debug helper 发送 JSON-RPC 请求。）
- [ ] 新建会话选择一台或多台主机后，侧栏/窗口副标题显示绑定，多选弹窗交互正常。
      （未验证：GUI 自动化受辅助功能权限影响，未完成多选弹窗的交互验收；
      绑定选择与展示逻辑已由核心层测试与实现自审覆盖。）
- [x] 使用真实 client token 连接 `wss://relay.zaowu.team`，relay 状态显示已连接。
      （已验证：2026-12-08 主实例日志显示「中继状态：已连接」。）
- [ ] 机器 `win-pc` 显示在线（监控探活正常）。
      （未验证：依赖真实 relay 与在线 agent。）
- [ ] 新建会话，输入「列出 win-pc 的进程」，`process_list` 工具卡片返回结果。
      （未验证：依赖真实 relay 往返与 MCP helper 端到端。）
- [ ] 触发一次本机 Bash 权限确认：先拒绝、再允许，行为分别正确。
      （未验证：需要可交互的 GUI；本次屏幕锁定，未做像素/交互验收。）
- [ ] 会话运行中强制结束 `claude` 进程，界面进入 stopped/failed 且可重试恢复。
      （未验证：需要可交互的 GUI 会话。）
- [ ] 深色模式与窗口缩放下的布局正常。
      （未验证：GUI 像素级检查未执行，屏幕锁定。）
- [ ] Claude CLI 已登录并能完成真实推理（非仅 `auth status` 探测）。
      （未验证：本次未执行真实 CLI 认证与推理。）
- [ ] Developer ID 签名 + 公证 + `spctl` 通过。
      （未验证：无 Apple Developer 证书与公证凭据，公证未运行；ad-hoc 路径已验证。）
- [ ] 用真实 Linux/macOS 主机完成直连登录（密钥与密码各一次）、首次指纹确认、
      侧栏「直连」入列与 15 秒探活。
      （未验证：需要用户指定的可登录主机；本次只有假验证器与 fixture。）
- [ ] 只读工具（如 file_list / process_list）直接返回结果、不弹审批；写入类操作
      （如 file_write）分别「拒绝」与「允许一次」；拒绝时远端零副作用，
      允许时工具卡片显示结果；60 秒超时按拒绝处理。
      （未验证：需要真实 CLI 推理与可交互 GUI。）
- [ ] 直连机器删除后，新建会话列表不再出现；重开旧会话提示目标已移除且不重连。
      （未验证：需要真实主机与真实会话转录。）
- [ ] Windows OpenSSH 目标在连接测试阶段明确报「暂不支持」。
      （未验证：无 Windows 实机。）
- [ ] 权限 sheet 与直连登录/审批 sheet 不同时抢占焦点。
      （未验证：需要同时触发两类请求的可交互 GUI 场景。）
