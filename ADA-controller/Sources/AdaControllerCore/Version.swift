// Version.swift
// AdaControllerCore 的版本常量。
//
// 职责：为应用、helper 与测试提供单一版本来源，避免多处硬编码版本号。
// 该值需与 Info.plist 的 CFBundleShortVersionString 保持一致（0.1.0）。

import Foundation

/// ADA-controller 的版本信息。
public enum AdaControllerVersion {
    /// 当前应用版本号，与 Info.plist 中 CFBundleShortVersionString 对齐。
    public static let value = "0.1.0"
}
