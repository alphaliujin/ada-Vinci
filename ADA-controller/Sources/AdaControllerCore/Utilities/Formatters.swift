// Formatters.swift
// UI 展示用的格式化工具：相对时间与字节数。
//
// 职责：为侧栏会话时间、状态栏与工具卡片提供统一、可测试的格式化输出，
// 避免格式逻辑散落在各视图中；本类型无状态，全部为纯函数。
//
// 设计取舍：
// - relativeTime 采用固定分段（刚刚 / 分钟 / 小时 / 天 / 绝对时间），
//   一周以上切换为 "yyyy-MM-dd HH:mm"，与聊天界面的信息密度匹配；
// - DateFormatter 每次调用新建：DateFormatter 非线程安全，且 locale / 时区
//   随用户环境变化，不做跨调用缓存；
// - bytes 使用 1024 进制（KB/MB/GB），保留一位小数，与 Finder 口径不同，
//   但符合「传输/日志体积」的常见直觉。

import Foundation

/// UI 展示格式化工具集（纯函数，无状态）。
public enum Formatters {

    // MARK: - 相对时间

    /// 把时间点格式化为相对当前时间的可读字符串。
    ///
    /// 分段规则（`now - date` 的差值）：
    /// - < 60 秒（含负差值/未来时间）：刚刚；
    /// - < 3600 秒：N 分钟前；
    /// - < 86400 秒：N 小时前；
    /// - < 604800 秒（一周）：N 天前；
    /// - 其余：按 "yyyy-MM-dd HH:mm" 显示绝对时间（en_US_POSIX，当前时区）。
    ///
    /// - Parameters:
    ///   - date: 要格式化的时间点。
    ///   - now: 参考的当前时间（测试可注入固定值）。
    public static func relativeTime(_ date: Date, now: Date = Date()) -> String {
        let delta = now.timeIntervalSince(date)
        // 负差值（未来时间）与不足 60 秒一律显示「刚刚」。
        if delta < 60 { return "刚刚" }
        if delta < 3600 { return "\(Int(delta / 60)) 分钟前" }
        if delta < 86400 { return "\(Int(delta / 3600)) 小时前" }
        if delta < 604800 { return "\(Int(delta / 86400)) 天前" }
        return absoluteDateFormatter().string(from: date)
    }

    // MARK: - 字节数

    /// 把字节数格式化为 1024 进制、一位小数的可读字符串。
    ///
    /// 规则：
    /// - ≤ 0：0 B；
    /// - < 1024：N B（整数）；
    /// - < 1 MiB：X.X KB；
    /// - < 1 GiB：X.X MB；
    /// - 其余：X.X GB。
    public static func bytes(_ value: Int64) -> String {
        if value <= 0 { return "0 B" }
        if value < 1024 { return "\(value) B" }
        if value < 1_048_576 {
            return String(format: "%.1f KB", Double(value) / 1024)
        }
        if value < 1_073_741_824 {
            return String(format: "%.1f MB", Double(value) / 1_048_576)
        }
        return String(format: "%.1f GB", Double(value) / 1_073_741_824)
    }

    // MARK: - 私有实现

    /// 绝对时间格式：en_US_POSIX 保证 24 小时制不随系统区域设置漂移；
    /// 时区使用用户当前时区，与菜单栏时钟一致。
    private static func absoluteDateFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }
}
