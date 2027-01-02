import Foundation
import ToolulaCore

/// Tests first, then the reviewer, who also sees what the tests said. Nothing here sends or changes work.
enum WorkflowChecker {
    /// This process is about to end. What a check finds from now on does not count.
    nonisolated(unsafe) static var leaving = false
    private static let tests = DispatchGroup()
    static func waitForTests() { _ = tests.wait(timeout: .now() + 3) }

    /// Nil: the workspace is busy or the workflow was stopped. The next tick decides.
    @MainActor static func run(_ step: TeamWorkflow.Step, of flow: UUID, db: ToolulaDatabase) async throws -> TeamWorkflow.Outcome? {
        var evidence: String?
        if let command = step.check.test {
            let outcome: TeamWorkflow.Outcome
            do { outcome = try await Task.detached { try test(command, step, of: flow, db: db) }.value }
            catch GitIssue.busy { return nil }
            if leaving { return nil }
            guard case .passed(let text) = outcome else { return outcome }
            evidence = text
        }
        guard let reviewer = step.check.reviewer, let model = step.check.model else { return .passed(evidence ?? "") }
        guard step.result?.isEmpty == false || step.files != nil else { return .failed(String(localized: "成员没有写明结果。")) }
        let roster = TeamMember.roster(try Positions(store: db).all(), try db.listBots())
        guard let member = roster.first(where: { $0.id == reviewer }) else { return .unclear(String(localized: "负责验收的成员已不在团队里。")) }
        do {
            let reply = try await TeamModel.answer(model, step.reviewMessages(name: member.name, duty: member.duty, tests: evidence,
                                                                             files: WorkflowFiles(db).excerpt(step.files ?? [])))
            let verdict = try FleetVerdict.parse(reply)
            let text = [evidence, member.name + "：" + verdict.summary].compactMap { $0 }.joined(separator: "\n")
            return verdict.approved ? .passed(text) : .failed(verdict.summary)
        } catch {
            if leaving { return nil }
            return .unclear(String(localized: "无法自动验收：\(error.localizedDescription)"))
        }
    }

    private static func test(_ command: String, _ step: TeamWorkflow.Step, of flow: UUID, db: ToolulaDatabase) throws -> TeamWorkflow.Outcome {
        let core = Positions(store: db)
        tests.enter()
        defer { tests.leave() }
        func stopped() -> Bool {
            if leaving { return true }
            let active = try? WorkflowStore(db).list(activeOnly: true).first { $0.id == flow }
            return active?.steps.contains { $0.id == step.id && $0.phase == .checking } != true
        }
        if step.member.hasPrefix("task-"), let job = try core.position(String(step.member.dropFirst(5))) {
            return try core.verify(job, command: command, stopped: stopped)
        }
        guard let receipt = step.receipt, let id = try db.botRun(id: receipt)?.worktreeId, let tree = try db.worktree(id: id) else {
            return .unclear(String(localized: "找不到这一步的工作区，没有运行测试。"))
        }
        return try core.verify(tree, command: command, scratch: core.testScratch(workspace: id), online: false, stopped: stopped)
    }
}
