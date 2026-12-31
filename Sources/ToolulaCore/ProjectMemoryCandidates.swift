import CryptoKit
import Foundation

/// Candidate project convention extracted locally from accepted (merged) Fleet outcomes.
/// Candidates are never auto-published; the user reviews, edits and confirms before saving.
public struct ProjectMemoryCandidate: Identifiable, Codable, Equatable, Sendable {
    public enum Category: String, Codable, Sendable {
        case verification
        case decision
        case convention
    }

    public let id: String
    public let category: Category
    public let text: String
    public let source: String
    public let createdAt: Date

    static func fingerprint(_ text: String) -> String {
        let normalized = text
            .lowercased()
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-*• \t\r\n"))
        return SHA256.hash(data: Data(normalized.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    static func containsSecret(_ text: String) -> Bool {
        let lower = text.lowercased()
        let markers = [
            "sk-", "ghp_", "gho_", "ghu_", "github_pat_", "akia", "bearer ",
            "begin private key", "password=", "passwd=", "secret=", "api_key=", "apikey=",
            "access_token=", "client_secret="
        ]
        if markers.contains(where: { lower.contains($0) }) { return true }
        if text.range(of: #"://[^/\s]+:[^/\s]+@"#, options: .regularExpression) != nil { return true }
        return false
    }

    static func splitStatements(_ raw: String) -> [String] {
        let parts = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: CharacterSet(charactersIn: "\n。；"))
        return parts.compactMap { part in
            let cleaned = part
                .trimmingCharacters(in: CharacterSet(charactersIn: "-*•0123456789.) \t\r\n"))
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            guard cleaned.count >= 6,
                  !cleaned.hasPrefix("diff --git"),
                  !cleaned.hasPrefix("@@"),
                  !cleaned.hasPrefix("+++"),
                  !cleaned.hasPrefix("---"),
                  !containsSecret(cleaned) else { return nil }
            let lower = cleaned.lowercased()
            if ["ok", "done", "merged", "passed", "lgtm", "已完成", "已合并", "已通过"].contains(lower) { return nil }
            return AgentHandoff.clip(cleaned, 200)
        }
    }
}

extension ToolulaDatabase {
    public func memoryCandidates(projectId: String, limit: Int = 20) throws -> [ProjectMemoryCandidate] {
        guard try project(id: projectId) != nil else { throw AgentRunError.wrongSession }
        let current = try projectMemory(projectId: projectId)
        let existingFingerprints = Set(
            current.text
                .components(separatedBy: "\n")
                .map { ProjectMemoryCandidate.fingerprint($0) }
        )
        let dismissed = Set(
            try db.query("SELECT fingerprint FROM project_memory_dismissed WHERE project_id=?", [.text(projectId)])
                .compactMap { $0.string("fingerprint") }
        )
        let runs = try listFleetRuns().filter { $0.projectId == projectId }
        let workers = try listFleetWorkers().filter { $0.status == .merged }
        let workersByRun = Dictionary(grouping: workers, by: \.runId)

        var seen = Set<String>()
        var candidates: [ProjectMemoryCandidate] = []

        func add(category: ProjectMemoryCandidate.Category, text: String, source: String, date: Date) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 6, !ProjectMemoryCandidate.containsSecret(trimmed) else { return }
            let fp = ProjectMemoryCandidate.fingerprint(trimmed)
            guard !existingFingerprints.contains(fp), !dismissed.contains(fp), seen.insert(fp).inserted else { return }
            // Also skip lines whose exact core text already sits inside saved memory.
            let lower = trimmed.lowercased()
            if !current.text.isEmpty && current.text.lowercased().contains(lower) { return }
            candidates.append(ProjectMemoryCandidate(id: fp, category: category, text: trimmed, source: source, createdAt: date))
        }

        for run in runs {
            for worker in (workersByRun[run.id] ?? []).sorted(by: { $0.updatedAt > $1.updatedAt }) {
                let receipt = try receipt(for: worker.id)
                let sha = receipt.map { String($0.head.prefix(8)) } ?? ""
                let source = [run.title, worker.role, sha].filter { !$0.isEmpty }.joined(separator: " · ")

                if let check = try checkHistory(workerId: worker.id).first(where: { $0.state == .passed }) {
                    if let cmd = check.test?.command {
                        add(category: .verification,
                            text: String(localized: "验收命令：\(cmd)（已在「\(worker.role)」通过合并检查）"),
                            source: source, date: check.date)
                    }
                    if !check.review.isEmpty {
                        for line in ProjectMemoryCandidate.splitStatements(check.review).prefix(2) {
                            add(category: .convention, text: line, source: source, date: check.date)
                        }
                    }
                }
                if let cp = try fleetCheckpoints(workerId: worker.id, latestOnly: true).first {
                    for line in ProjectMemoryCandidate.splitStatements(cp.done).prefix(2) {
                        add(category: .decision, text: line, source: source, date: cp.date)
                    }
                    if !cp.verification.isEmpty, cp.verification.lowercased() != "untested", cp.verification.lowercased() != "n/a" {
                        for line in ProjectMemoryCandidate.splitStatements(cp.verification).prefix(1) {
                            add(category: .verification, text: line, source: source, date: cp.date)
                        }
                    }
                } else if let summary = receipt?.summary, !summary.isEmpty {
                    for line in ProjectMemoryCandidate.splitStatements(summary).prefix(2) {
                        add(category: .decision, text: line, source: source, date: worker.updatedAt)
                    }
                }
            }
        }

        candidates.sort { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.id < rhs.id
        }
        return Array(candidates.prefix(max(1, limit)))
    }

    public func dismissMemoryCandidate(projectId: String, fingerprint: String) throws {
        guard try project(id: projectId) != nil else { throw AgentRunError.wrongSession }
        guard !fingerprint.isEmpty, fingerprint.count <= 64 else {
            throw WorkspaceError.invalidArgument("Invalid candidate fingerprint.")
        }
        try db.run("""
            INSERT OR REPLACE INTO project_memory_dismissed(project_id, fingerprint, dismissed_at)
            VALUES(?, ?, ?)
            """, [.text(projectId), .text(fingerprint), .double(Date().timeIntervalSince1970)])
    }

    @discardableResult
    public func appendProjectMemory(_ lines: [String], projectId: String, revision: Int) throws -> ProjectMemory {
        let cleaned = lines
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-*• \t\r\n")) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return try projectMemory(projectId: projectId) }
        let current = try projectMemory(projectId: projectId)
        guard current.revision == revision else {
            throw WorkspaceError.invalidArgument(String(localized: "项目记忆已更新。请重新加载后合并修改。"))
        }
        let bullets = cleaned.map { "- \($0)" }.joined(separator: "\n")
        let next = current.text.isEmpty ? bullets : current.text + "\n" + bullets
        return try saveProjectMemory(next, projectId: projectId, revision: revision)
    }
}
