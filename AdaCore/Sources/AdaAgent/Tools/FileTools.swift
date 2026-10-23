import Foundation
import Darwin
import AdaProtocol

public func registerFileTools(_ registry: inout ToolRegistry) {
    registry.register(Tool(name: "file_read", description: "读文件（分页，base64）",
        schemaJSON: #"{"type":"object","required":["path"],"properties":{"path":{"type":"string"},"offset":{"type":"integer","default":0},"limit":{"type":"integer","default":262144}}}"#) { args, _ in
        try readFile(args)
    })
    registry.register(Tool(name: "file_write", description: "写文件（base64）",
        schemaJSON: #"{"type":"object","required":["path","data"],"properties":{"path":{"type":"string"},"data":{"type":"string"},"mode":{"type":"integer","default":420}}}"#) { args, _ in
        try writeFile(args)
    })
    registry.register(Tool(name: "file_edit", description: "编辑文件（oldText 唯一匹配替换）",
        schemaJSON: #"{"type":"object","required":["path","oldText","newText"],"properties":{"path":{"type":"string"},"oldText":{"type":"string"},"newText":{"type":"string"}}}"#) { args, _ in
        try editFile(args)
    })
    registry.register(Tool(name: "file_list", description: "列目录（单层非递归）",
        schemaJSON: #"{"type":"object","required":["path"],"properties":{"path":{"type":"string"}}}"#) { args, _ in
        try listDir(args)
    })
    registry.register(Tool(name: "file_stat", description: "文件元信息",
        schemaJSON: #"{"type":"object","required":["path"],"properties":{"path":{"type":"string"}}}"#) { args, _ in
        try statPath(args)
    })
    registry.register(Tool(name: "file_delete", description: "删除文件/空目录",
        schemaJSON: #"{"type":"object","required":["path"],"properties":{"path":{"type":"string"}}}"#) { args, _ in
        try deletePath(args)
    })
}

private let fileReadDefaultLimit = 262_144
private let maxFileReadLimit = 32 << 20 // base64 后 ~42.7 MiB，为 spec §4.5 的 64 MiB 行上限留出 JSON 余量
private let maxFileEditBytes = 32 << 20 // file_edit 需整文件入内存并做 4x 瞬时拷贝

private func obj(_ data: Data) -> [String: Any] {
    ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
}

private func notFound(_ path: String) -> RPCError {
    RPCError(code: -32003, message: "目标不存在: \(path)")
}

private func requirePath(_ o: [String: Any]) throws -> String {
    guard let path = o["path"] as? String, !path.isEmpty else {
        throw RPCError(code: -32602, message: "path 必填")
    }
    return path
}

private func errnoMessage() -> String {
    String(cString: strerror(errno))
}

/// 与 Go `statRegular` 一致：os.Stat 跟随符号链接，目录与非普通文件分别报错。
/// FIFO/设备/套接字在 open/read 时可能无限阻塞，而引擎只有单个串行 worker，
/// 必须在打开前拒绝。
private func statRegular(_ path: String) throws -> stat {
    var st = stat()
    guard stat(path, &st) == 0 else { throw notFound(path) }
    let type = st.st_mode & S_IFMT
    if type == S_IFDIR {
        throw RPCError(code: -32602, message: "path 是目录: \(path)")
    }
    if type != S_IFREG {
        throw RPCError(code: -32602, message: "仅支持普通文件: \(path)")
    }
    return st
}

/// 与 Go `filepath.Dir` 对齐：裸文件名（无目录部分）的父目录是 "."。
private func parentDirectory(of path: String) -> String {
    let parent = (path as NSString).deletingLastPathComponent
    return parent.isEmpty ? "." : parent
}

private func readFile(_ raw: Data) throws -> [String: Any] {
    let o = obj(raw)
    let path = try requirePath(o)
    let offset = (o["offset"] as? NSNumber)?.int64Value ?? 0
    var limit = (o["limit"] as? NSNumber)?.int64Value ?? 0
    if limit <= 0 { limit = Int64(fileReadDefaultLimit) }
    if limit > Int64(maxFileReadLimit) { limit = Int64(maxFileReadLimit) }
    if offset < 0 { throw RPCError(code: -32602, message: "offset 不得为负") }
    let st = try statRegular(path)
    let total = st.st_size
    let handle: FileHandle
    do {
        handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
    } catch {
        throw notFound(path)
    }
    defer { try? handle.close() }
    do {
        try handle.seek(toOffset: UInt64(offset))
    } catch {
        throw RPCError(code: -32003, message: "seek 失败: \(error)")
    }
    // 循环读满缓冲区（等价 Go io.ReadFull）：FUSE/网络盘允许合法短读，
    // 单次 Read 的短读不能直接判定 EOF。
    var data = Data()
    var eof = false
    while data.count < Int(limit) {
        let remaining = Int(limit) - data.count
        let chunk: Data?
        do {
            chunk = try handle.read(upToCount: remaining)
        } catch {
            throw RPCError(code: -32003, message: "读取失败: \(error)")
        }
        guard let chunk = chunk, !chunk.isEmpty else {
            eof = true
            break
        }
        data.append(chunk)
    }
    return ["data": data.base64EncodedString(), "totalSize": Int(total), "eof": eof]
}

/// Go `checkWritableTarget` 的等价实现：FIFO/设备在 open 阶段会无限阻塞，
/// 必须拒绝；不存在的路径只有在父目录可用时才允许新建。越过 ENOENT 的
/// Stat 失败一律按拒绝处理（fail-closed）。返回目标是否已存在。
private func checkWritableTarget(_ path: String) throws -> Bool {
    var st = stat()
    if stat(path, &st) == 0 {
        if (st.st_mode & S_IFMT) != S_IFREG {
            throw RPCError(code: -32602, message: "仅支持普通文件: \(path)")
        }
        return true
    }
    if errno != ENOENT {
        throw RPCError(code: -32602, message: "无法检查目标文件: \(path)")
    }
    let parent = parentDirectory(of: path)
    var parentStat = stat()
    guard stat(parent, &parentStat) == 0, (parentStat.st_mode & S_IFMT) == S_IFDIR else {
        throw RPCError(code: -32602, message: "目标目录不存在或不可用: \(parent)")
    }
    return false
}

private func writeAll(_ fd: Int32, _ data: Data, errorPrefix: String) throws {
    try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
        guard let base = buffer.baseAddress else { return }
        var written = 0
        while written < buffer.count {
            let n = Darwin.write(fd, base.advanced(by: written), buffer.count - written)
            if n < 0 {
                if errno == EINTR { continue }
                throw RPCError(code: -32003, message: "\(errorPrefix): \(errnoMessage())")
            }
            if n == 0 {
                throw RPCError(code: -32003, message: "\(errorPrefix): write 返回 0 字节")
            }
            written += n
        }
    }
}

private func writeFile(_ raw: Data) throws -> [String: Any] {
    let o = obj(raw)
    guard let path = o["path"] as? String, !path.isEmpty,
          let b64 = o["data"] as? String else {
        throw RPCError(code: -32602, message: "path/data 必填")
    }
    guard let data = Data(base64Encoded: b64) else {
        throw RPCError(code: -32602, message: "data 非合法 base64")
    }
    // Go 语义：mode 为 0/缺省时用 0644；JSON 数字是 POSIX 权限位（420 = 0o644）。
    var mode = mode_t(0o644)
    if let number = o["mode"] as? NSNumber {
        let requested = number.uint32Value & 0o777
        if requested != 0 { mode = mode_t(requested) }
    }
    _ = try checkWritableTarget(path)
    // open + 原位截断写：跟随符号链接写目标（与 Go os.WriteFile 一致），
    // 不会像 Foundation 原子写那样把链接本身替换成普通文件。
    // Go os.WriteFile 语义：mode 仅在创建时生效且受 umask 掩码，
    // 绝不修改已存在文件的权限——因此这里不做任何 chmod。
    let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, mode)
    if fd < 0 { throw RPCError(code: -32003, message: "写入失败: \(errnoMessage())") }
    defer { close(fd) }
    try writeAll(fd, data, errorPrefix: "写入失败")
    return ["written": data.count]
}

/// 原位截断写回，保留文件原有权限与符号链接语义（Go os.WriteFile 对已存在文件的行为）。
private func overwriteFile(_ path: String, _ data: Data) throws {
    let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    if fd < 0 { throw RPCError(code: -32003, message: "写回失败: \(errnoMessage())") }
    defer { close(fd) }
    try writeAll(fd, data, errorPrefix: "写回失败")
}

private func editFile(_ raw: Data) throws -> [String: Any] {
    let o = obj(raw)
    guard let path = o["path"] as? String, !path.isEmpty,
          let oldText = o["oldText"] as? String, !oldText.isEmpty,
          let newText = o["newText"] as? String else {
        throw RPCError(code: -32602, message: "path/oldText 必填")
    }
    let st = try statRegular(path)
    if st.st_size > Int64(maxFileEditBytes) {
        throw RPCError(code: -32602, message: "文件过大（\(st.st_size) 字节，上限 \(maxFileEditBytes)），file_edit 需整文件读入")
    }
    let content: Data
    do {
        content = try Data(contentsOf: URL(fileURLWithPath: path))
    } catch {
        throw notFound(path)
    }
    // 与 Go strings.Count/Replace 一致：按字节、非重叠匹配（可编辑非 UTF-8 文件）。
    let needle = Data(oldText.utf8)
    let replacement = Data(newText.utf8)
    var count = 0
    var cursor = content.startIndex
    while cursor < content.endIndex,
          let match = content.range(of: needle, in: cursor..<content.endIndex) {
        count += 1
        cursor = match.upperBound
    }
    if count == 0 {
        // spec §4.2：仅 strings.Count==1 允许；零匹配同样归 -32002。
        throw RPCError(code: -32002, message: "oldText 未在文件中出现（-32002：需唯一匹配）")
    }
    if count > 1 {
        throw RPCError(code: -32002, message: "oldText 出现 \(count) 次，必须唯一")
    }
    guard let match = content.range(of: needle) else {
        throw RPCError(code: -32002, message: "oldText 未出现")
    }
    var updated = content
    updated.replaceSubrange(match, with: replacement)
    try overwriteFile(path, updated)
    return ["replaced": 1]
}

/// Go 字符串比较按 UTF-8 字节序；目录条目排序必须一致。
private func byteWiseLess(_ a: String, _ b: String) -> Bool {
    a.utf8.lexicographicallyPrecedes(b.utf8)
}

private func listDir(_ raw: Data) throws -> [String: Any] {
    let path = try requirePath(obj(raw))
    let names: [String]
    do {
        names = try FileManager.default.contentsOfDirectory(atPath: path)
    } catch {
        throw notFound(path)
    }
    // 批量条目共享单个 formatter：ISO8601DateFormatter 构造开销大，逐条目
    // 构造在长目录下被放大；复用限制在本调用内（formatter 非线程安全）。
    let formatter = rfc3339Formatter()
    var entries: [[String: Any]] = []
    for name in names.sorted(by: byteWiseLess) {
        let full = (path as NSString).appendingPathComponent(name)
        var st = stat()
        // 符号链接不跟随：与 Go os.ReadDir 的 Lstat 语义一致。
        guard lstat(full, &st) == 0 else { continue }
        entries.append([
            "name": name,
            "size": Int(st.st_size),
            "isDir": (st.st_mode & S_IFMT) == S_IFDIR,
            "modTime": formatter.string(from: Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec))),
        ])
    }
    return ["entries": entries]
}

private func statPath(_ raw: Data) throws -> [String: Any] {
    let path = try requirePath(obj(raw))
    var st = stat()
    guard stat(path, &st) == 0 else { throw notFound(path) }
    return [
        "size": Int(st.st_size),
        "isDir": (st.st_mode & S_IFMT) == S_IFDIR,
        "modTime": rfc3339(Double(st.st_mtimespec.tv_sec)),
        "mode": modeString(st.st_mode),
    ]
}

private func deletePath(_ raw: Data) throws -> [String: Any] {
    let path = try requirePath(obj(raw))
    // Lstat：符号链接按链接本身判定，才能删除指向目录/悬空的链接
    // （与 file_list 的非跟随语义一致）；stat 会跟随目标导致误判。
    var st = stat()
    guard lstat(path, &st) == 0 else { throw notFound(path) }
    if (st.st_mode & S_IFMT) == S_IFDIR {
        // rmdir 是原子的权威判空：非空时以 ENOTEMPTY/EEXIST 失败，绝不递归删除。
        // 不能先列目录再删——检查与删除之间的竞态会静默递归删掉新出现的文件，
        // 违反 v1「不支持递归删除」契约（Go os.Remove 同样依赖 ENOTEMPTY）。
        if rmdir(path) != 0 {
            let code = errno
            if code == ENOTEMPTY || code == EEXIST {
                throw RPCError(code: -32602, message: "目录非空，v1 不支持递归删除")
            }
            throw RPCError(code: -32003, message: "删除失败: \(String(cString: strerror(code)))")
        }
    } else {
        // 文件与符号链接统一 unlink：符号链接删除链接本身，不触达目标。
        if unlink(path) != 0 {
            let code = errno
            if code == ENOENT { throw notFound(path) }
            throw RPCError(code: -32003, message: "删除失败: \(String(cString: strerror(code)))")
        }
    }
    return ["deleted": true]
}

/// ISO8601DateFormatter 非线程安全，因此不设全局共享实例：单条目场景
/// （file_stat / rfc3339）每次构造，批量场景（listDir）在单次调用内复用。
private func rfc3339Formatter() -> ISO8601DateFormatter {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    formatter.timeZone = TimeZone(identifier: "UTC")
    return formatter
}

private func rfc3339(_ interval: TimeInterval) -> String {
    rfc3339Formatter().string(from: Date(timeIntervalSince1970: interval))
}

/// 与 Go `fs.FileMode.String()` 对齐：按 d a l T L D p S u g c t ? 的顺序
/// 输出特殊位前缀，再接 9 位 rwx。POSIX mode 无法得到的位（append/exclusive/
/// temporary）不会出现；无特殊位时以 "-" 开头。
private func modeString(_ mode: mode_t) -> String {
    let type = mode & S_IFMT
    var flags = ""
    if type == S_IFDIR { flags.append("d") }
    if type == S_IFLNK { flags.append("L") }
    if type == S_IFBLK || type == S_IFCHR { flags.append("D") }
    if type == S_IFIFO { flags.append("p") }
    if type == S_IFSOCK { flags.append("S") }
    if mode & S_ISUID != 0 { flags.append("u") }
    if mode & S_ISGID != 0 { flags.append("g") }
    if type == S_IFCHR { flags.append("c") }
    if mode & S_ISVTX != 0 { flags.append("t") }
    if flags.isEmpty { flags = "-" }
    let bits: [mode_t] = [
        S_IRUSR, S_IWUSR, S_IXUSR,
        S_IRGRP, S_IWGRP, S_IXGRP,
        S_IROTH, S_IWOTH, S_IXOTH,
    ]
    let rwx = Array("rwxrwxrwx")
    var out = flags
    for (index, bit) in bits.enumerated() {
        out.append(mode & bit != 0 ? rwx[index] : "-")
    }
    return out
}
