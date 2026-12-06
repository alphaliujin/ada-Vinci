# ADA-controller

ADA-controller 是 ada Vinci 的 macOS 原生控制端（macOS 14+，SwiftUI），
通过 relay 监控被控机器、运行 Claude Code 会话，并内置 `ada-mcp` helper
以 stdio MCP 提供远程工具。

> 当前为工程骨架阶段：仅包含可构建的空窗口、图标生成脚本与构建脚本。
> 完整架构、构建/测试/发布/公证与排障文档将在后续任务补齐。

## 目录结构

```
ADA-controller/
├── project.yml          # XcodeGen 工程定义（工程文件由 xcodegen 生成，不入库）
├── Sources/
│   ├── AdaControllerApp/    # App 入口、Info.plist、Assets
│   ├── AdaControllerUI/     # SwiftUI 视图层
│   ├── AdaControllerCore/   # 模型/服务/协议适配核心层
│   └── ada-mcp/             # 随包的 stdio MCP server（嵌入 Contents/Helpers）
├── Tests/AdaControllerCoreTests/  # 核心层单元测试
└── scripts/                 # make-icon.swift、build.sh
```

## 构建

需要 Xcode 与 [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`）。

```bash
cd ADA-controller
xcodegen generate
xcodebuild -project ADA-controller.xcodeproj -scheme AdaControllerApp \
  -configuration Debug -derivedDataPath ../build/ada-controller build
```

或直接运行 `./scripts/build.sh`（生成工程、Debug 构建并校验签名）。

## 测试

```bash
cd ADA-controller
xcodegen generate
xcodebuild -project ADA-controller.xcodeproj -scheme AdaControllerApp \
  -configuration Debug -derivedDataPath ../build/ada-controller test
```

## 图标

应用图标由 `scripts/make-icon.swift` 以 AppKit/CoreGraphics 绘制并写入
`Sources/AdaControllerApp/Assets.xcassets/AppIcon.appiconset/`（PNG 与
Contents.json 已入库，通常无需重复执行）：

```bash
cd ADA-controller
swift scripts/make-icon.swift
```
