# 概览页服务器指标设计

- 日期：2026-12-11
- 范围：ada-relay 仪表盘概览页 + 新增只读管理接口
- 状态：已实现
- 依赖：仓库已有 `github.com/shirou/gopsutil/v4`（纯 Go，跨平台，无需新增依赖）

## 1. 意图

概览页目前只有“被控在线 / 控制端在线”两张统计卡。用户希望看到中转服务器当前的
CPU、内存、磁盘空间、网络流量等运行状态，便于判断机器是否健康。

## 2. 目标 / 非目标

### 目标

- 新增 `GET /api/host-metrics`（adminAuth），返回整机指标 JSON。
- 概览页保留在线数两张卡，并新增 CPU、内存、磁盘、网络四张指标卡；每 5 秒刷新。
- 指标：CPU 使用率 + 1/5/15 分钟负载；内存已用/总量/百分比；根文件系统已用/总量/
  百分比；网络实时收发速率 + 累计收发；系统运行时长。
- 采集失败或平台不支持时页面显示“不可用”，不影响其它区块。
- 测试可注入假采集器，不依赖真实机器负载。

### 非目标

- 历史曲线、图表、告警、阈值通知。
- 进程级指标（relay 进程自身 CPU/内存）、容器/虚拟机层指标。
- 多磁盘、多网卡分项；只展示根文件系统与全部网卡合计。
- 新依赖；不改 agent/协议。

## 3. 接口

`GET /api/host-metrics`（`adminAuth`，本地与公网管理面均可用）：

```json
{
  "cpu_percent": 12.3,
  "cpu_available": true,
  "load1": 0.42, "load5": 0.35, "load15": 0.30,
  "mem_total": 8589934592,
  "mem_used": 3435973837,
  "mem_percent": 40.0,
  "disk_total": 42949672960,
  "disk_used": 12884901888,
  "disk_percent": 30.0,
  "net_rx_per_sec": 1258291.2,
  "net_tx_per_sec": 314572.8,
  "net_rx_total": 13207024435,
  "net_tx_total": 4831838208,
  "uptime_seconds": 864000,
  "sampled_at": "2026-12-11T14:30:00Z"
}
```

- 字节均为 uint64；速率按两次采样之间的字节差 / 时间差计算。
- CPU/内存/磁盘失败 → 500 `{"error":"metrics unavailable"}`；负载/网络失败只把对应
  字段置 0 并附 `load_available` / `net_available: false`。
- 采样器有 1 秒最小间隔缓存，避免多个页面同时刷新重复采样。

## 4. 采集实现（`relay/metrics.go`）

- `hostMetricsSampler` 接口：`snapshot(ctx) (hostMetrics, error)`。
- 生产实现 `gopsutilMetrics`：
  - CPU：`cpu.PercentWithContext(ctx, 0, false)`（自上次调用以来）；首次调用先取一次
    样本、等待 200ms 再取一次，避免首屏恒为 0。
  - 内存：`mem.VirtualMemoryWithContext`。
  - 磁盘：`disk.UsageWithContext("/")`（根文件系统）。
  - 网络：`net.IOCountersWithContext(ctx, false)` 汇总；与上次样本算速率；首次速率为 0。
  - 负载：`load.AvgWithContext`（Windows/不支持时置 0 并标记不可用）。
  - 运行时长：`host.InfoWithContext().Uptime`。
  - 互斥锁保护上次网络计数与时间；1 秒内返回缓存快照。
- `ServerDeps` 增加可选 `Metrics hostMetricsSampler`；`newServer` 默认使用生产实现，
  测试注入假采集器。

## 5. 概览页

- 保留“被控在线 / 控制端在线”两张统计卡。
- 新增指标网格（2×2，窄屏单列）：
  - CPU：大号百分比 + “负载 1/5/15”说明 + 进度条。
  - 内存：`已用 / 总量 (百分比)` + 进度条。
  - 磁盘：`已用 / 总量 (百分比)` + 进度条。
  - 网络：`↓ 速率 / ↑ 速率` + 累计收发说明。
- 进度条颜色：<80% 品牌绿、≥80% 警告橙、≥90% 错误红。
- `fmtBytes` 扩展到 GiB/TiB；速率显示为 `x/s`。
- 登录后 `connect()` 调用一次，并每 5 秒刷新；`document.hidden` 时跳过。
- 接口失败时显示“不可用”，不阻塞在线数或其它页面。

## 6. 安全

- 接口挂 `adminAuth`，与 `/api/machines` 相同；公网只读仪表盘可见（需 admin 登录）。
- 只返回聚合数值，不返回进程列表、文件路径或网络连接明细。

## 7. 测试

- 纯函数：速率计算（正常、零间隔、计数器回绕/负差按 0）。
- Handler：未鉴权 401；注入假采集器 200 且字段完整；采集错误 500。
- UI：静态断言 `metricCpu`/`metricMem`/`metricDisk`/`metricNet`、`/api/host-metrics`、
  5 秒轮询与进度条元素。
- 浏览器：登录后概览显示四张指标卡，数值非空；等待一轮刷新后变化；窄屏单列。
- `go test ./...` 全绿；生产机 Linux 手工确认 CPU/内存/磁盘/网络数值合理。
