// FormattersTests.swift
// UI 格式化工具（Formatters）的契约测试。
//
// 覆盖：
// - relativeTime 的全部分段边界：59s/60s、3599s/3600s、
//   86399s/86400s、604799s/604800s，以及未来时间（负差值）；
// - 604800s 及以上走 "yyyy-MM-dd HH:mm" 绝对时间（en_US_POSIX、当前时区）；
// - bytes 的边界：0/负值/1023/1024/1536/1 MiB/1.5 MiB/1 GiB/2 GiB。

import Foundation
import XCTest
@testable import AdaControllerCore

final class FormattersTests: XCTestCase {

    /// 固定「当前时间」，避免测试依赖真实时钟。
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// 构造 now 之前 delta 秒的时间点。
    private func ago(_ delta: TimeInterval) -> Date {
        now.addingTimeInterval(-delta)
    }

    /// 按规范复刻绝对时间格式，作为 604800s 及以上分支的期望值。
    private func expectedAbsoluteString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    // MARK: - relativeTime 分段

    func testRelativeTimeUnderOneMinuteIsJustNow() {
        XCTAssertEqual(Formatters.relativeTime(ago(0), now: now), "刚刚")
        XCTAssertEqual(Formatters.relativeTime(ago(1), now: now), "刚刚")
        XCTAssertEqual(Formatters.relativeTime(ago(59), now: now), "刚刚",
                       "59 秒应仍显示「刚刚」")
        // 未来时间（负差值）同样显示「刚刚」。
        XCTAssertEqual(Formatters.relativeTime(ago(-5), now: now), "刚刚")
    }

    func testRelativeTimeMinutes() {
        XCTAssertEqual(Formatters.relativeTime(ago(60), now: now), "1 分钟前",
                       "60 秒整应进入分钟段")
        XCTAssertEqual(Formatters.relativeTime(ago(119), now: now), "1 分钟前")
        XCTAssertEqual(Formatters.relativeTime(ago(3599), now: now), "59 分钟前",
                       "3599 秒应仍为 59 分钟")
    }

    func testRelativeTimeHours() {
        XCTAssertEqual(Formatters.relativeTime(ago(3600), now: now), "1 小时前",
                       "3600 秒整应进入小时段")
        XCTAssertEqual(Formatters.relativeTime(ago(86399), now: now), "23 小时前",
                       "86399 秒应仍为 23 小时")
    }

    func testRelativeTimeDays() {
        XCTAssertEqual(Formatters.relativeTime(ago(86400), now: now), "1 天前",
                       "86400 秒整应进入天段")
        XCTAssertEqual(Formatters.relativeTime(ago(604799), now: now), "6 天前",
                       "604799 秒应仍为 6 天")
    }

    func testRelativeTimeAbsoluteBeyondOneWeek() {
        let date = ago(604800)
        XCTAssertEqual(Formatters.relativeTime(date, now: now),
                       expectedAbsoluteString(date),
                       "604800 秒整应切换为 yyyy-MM-dd HH:mm 绝对时间")

        let older = ago(90 * 86400)
        XCTAssertEqual(Formatters.relativeTime(older, now: now),
                       expectedAbsoluteString(older))
    }

    // MARK: - bytes

    func testBytesNonPositiveIsZero() {
        XCTAssertEqual(Formatters.bytes(0), "0 B")
        XCTAssertEqual(Formatters.bytes(-1), "0 B")
        XCTAssertEqual(Formatters.bytes(Int64.min), "0 B")
    }

    func testBytesBytesRange() {
        XCTAssertEqual(Formatters.bytes(1), "1 B")
        XCTAssertEqual(Formatters.bytes(1023), "1023 B", "小于 1024 按字节显示")
    }

    func testBytesKilobytes() {
        XCTAssertEqual(Formatters.bytes(1024), "1.0 KB", "1024 字节整应进入 KB")
        XCTAssertEqual(Formatters.bytes(1536), "1.5 KB", "1536 字节应为 1.5 KB（1024 进制）")
    }

    func testBytesMegabytesAndGigabytes() {
        XCTAssertEqual(Formatters.bytes(1_048_576), "1.0 MB", "1 MiB 整应进入 MB")
        XCTAssertEqual(Formatters.bytes(1_572_864), "1.5 MB")
        XCTAssertEqual(Formatters.bytes(1_073_741_824), "1.0 GB", "1 GiB 整应进入 GB")
        XCTAssertEqual(Formatters.bytes(2_147_483_648), "2.0 GB")
    }
}
