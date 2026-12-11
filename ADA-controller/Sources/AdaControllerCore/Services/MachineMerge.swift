// MachineMerge.swift
// 合并 relay 机器列表与直连机器列表：直连机器优先（同名时丢弃 relay 行），
// 其余保持各自原有顺序（relay 在前、直连在后）。

public enum MachineMerge {
    public static func merging(relay: [MachineStatus],
                               direct: [MachineStatus]) -> [MachineStatus] {
        let directNames = Set(direct.map(\.name))
        return relay.filter { !directNames.contains($0.name) } + direct
    }
}
