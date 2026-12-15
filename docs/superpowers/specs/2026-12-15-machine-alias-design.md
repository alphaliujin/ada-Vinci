# 被控机器别名功能设计

## 目标

- 控制端侧栏被控机器右键菜单：无别名时「增加别名」，已有别名时「修改别名」「恢复原名」。
- 设置别名后机器列表（侧栏与新建会话主机选择）显示别名，不再显示原主机名；路由/会话绑定/日志仍使用原机器标识。
- 控制端本地别名持久化在 `config.json` 的 `machineAliases`（机器标识 → 别名）。
- 中继机器别名自动同步到 relay（使用现有控制端令牌调用新接口）；relay 持久化别名并在仪表盘被控连接表「标识」与「系统」之间展示「别名」列，无别名留空。
- 直连机器仅本地保存别名，不同步 relay。

## 约束

- 别名去首尾空白，非空、≤64 字符、不含控制/格式字符；允许与其它机器重名。
- 控制端进入监控（启动/保存配置）时将本地中继机器别名同步一遍，避免离线期间修改或 relay 重启造成丢失。
- 控制端与 relay 的现有协议/V1 不变，只新增可选字段与 HTTP 接口。

## 实现

- 控制端 Core：`MachineAliases` 校验工具、`RelayAliasClient`（PUT 别名，Bearer 控制端令牌）、`AppConfig.machineAliases`、`DiscoveredMachine.alias`。
- 控制端 UI：`AppState.setMachineAlias` 保存配置并异步同步 relay；`AppState.machines` 用别名覆盖 `displayName`；`SidebarView` 右键菜单与别名编辑 sheet。
- relay：`machine_aliases_file`（默认 `machine-aliases.json`）持久化 `map[机器标识]别名`；`PUT /api/discovery/machines/{key}/alias`（控制端令牌鉴权，空 alias 删除），更新后 `notifyState()`；`MachineInfo` 与发现接口带 `alias`；仪表盘新增别名列。
