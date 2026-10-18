import Foundation

public enum LocalPaths {
    public static var supportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AdaLocal", isDirectory: true)
    }

    public static var configURL: URL {
        if let override = ProcessInfo.processInfo.environment["ADA_LOCAL_CONFIG"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return supportDirectory.appendingPathComponent("config.json")
    }

    public static var socketPath: String {
        if let override = ProcessInfo.processInfo.environment["ADA_LOCAL_SOCKET"], !override.isEmpty {
            return override
        }
        return supportDirectory.appendingPathComponent("ada-local.sock").path
    }

    public static func appBundlePath() -> String? {
        if let override = ProcessInfo.processInfo.environment["ADA_LOCAL_APP"], !override.isEmpty {
            return override
        }
        let path = Bundle.main.bundleURL.path
        return path.hasSuffix(".app") ? path : nil
    }

    public static func ensureSupportDirectory() throws {
        try FileManager.default.createDirectory(
            at: supportDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
    }
}
