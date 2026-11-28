package agent

import "fmt"

// byteUnits KiB 及以上的单位（1024 进制）。B 单独处理，不带小数。
var byteUnits = []string{"KiB", "MiB", "GiB", "TiB", "PiB", "EiB"}

// FormatBytes 人类可读字节数：B 不带小数；KiB 起按 1024 进制保留 1 位小数。
// 负数/零按 0 B 处理（流量计数本不会为负）。
func FormatBytes(n int64) string {
	if n <= 0 {
		return "0 B"
	}
	if n < 1024 {
		return fmt.Sprintf("%d B", n)
	}
	v := float64(n)
	unit := byteUnits[0]
	for i := range byteUnits {
		v /= 1024
		unit = byteUnits[i]
		if v < 1024 || i == len(byteUnits)-1 {
			break
		}
	}
	return fmt.Sprintf("%.1f %s", v, unit)
}

// FormatAttached 本地接入台数文案。
func FormatAttached(n int) string {
	if n <= 0 {
		return "未接入"
	}
	return fmt.Sprintf("已接入（%d）", n)
}

// LevelLabel 日志级别标签；Info 不带标签（返回空串）。
func LevelLabel(l LogLevel) string {
	switch l {
	case LogWarn:
		return "警告"
	case LogError:
		return "错误"
	default:
		return ""
	}
}

// FormatLogLine 单条日志行：HH:MM:SS + 两个空格 + [级别 + 两个空格] + 文本。
func FormatLogLine(e LogEntry) string {
	ts := e.Time.Format("15:04:05")
	if label := LevelLabel(e.Level); label != "" {
		return ts + "  " + label + "  " + e.Text
	}
	return ts + "  " + e.Text
}
