extension FleetReport {
    public var progressSummary: String {
        let merged = tasks.filter { $0.mergedCommit != nil }.count
        let recovered = tasks.filter { item in
            item.checks.first?.state == .passed &&
            item.checks.dropFirst().contains { ($0.testExit ?? 0) != 0 }
        }.count
        return "Merged \(merged)/\(tasks.count) | Recovered \(recovered)"
    }
}
