import CryptoKit
import Foundation

/// What the phone sees of a workflow. A decision is bound to exactly this.
struct RemoteWorkflowStep: Encodable {
    struct Item: Encodable { let name: String; let size: Int }

    let run, id: UUID
    let goal, member, task, state: String
    /// "approve", "review", or nil when there is nothing to decide.
    let decision: String?
    let failed: Bool
    let brief, criteria, feedback, input, result, verdict: String?
    let files: [Item]
    let stamp: String

    /// The steps that wait for the owner, or the current one when none does.
    static func all(_ run: TeamWorkflow) -> [RemoteWorkflowStep] {
        let open = run.state.terminal ? [] : run.steps.filter { [.waiting, .reviewing].contains($0.phase) }
        return (open.isEmpty ? [run.current] : open).map { RemoteWorkflowStep(run, $0) }
    }

    static func files(_ step: TeamWorkflow.Step) -> [TeamWorkflow.File] { (step.phase == .waiting ? step.inputFiles : step.files) ?? [] }

    init(_ run: TeamWorkflow, _ step: TeamWorkflow.Step) {
        let waiting = step.phase == .waiting, files = Self.files(step)
        func text(_ value: String?) -> String? { value?.isEmpty == false ? value : nil }
        self.run = run.id
        id = step.id
        goal = run.goal
        member = step.name
        task = step.task
        decision = run.state.terminal ? nil : waiting ? "approve" : step.phase == .reviewing ? "review" : nil
        state = decision == nil ? run.state.rawValue : waiting ? "waiting" : "reviewing"
        failed = step.failed
        brief = text(step.brief)
        criteria = text(step.check.criteria)
        feedback = waiting ? text(step.feedback) : nil
        input = waiting ? text(step.input) : nil
        result = waiting ? nil : text(step.result)
        verdict = waiting ? nil : text(run.state.terminal ? run.issue ?? step.verdict : step.verdict)
        self.files = files.map { Item(name: $0.name, size: $0.size) }
        let parts = [run.id.uuidString, step.id.uuidString, state, "\(step.attempt)", "\(failed)", goal, member, task, brief, criteria, feedback, input, result, verdict]
            .map { $0 ?? "\u{0}" } + files.flatMap { [$0.name, $0.sha] }
        stamp = SHA256.hash(data: (try? JSONEncoder().encode(parts)) ?? Data()).map { String(format: "%02x", $0) }.joined()
    }
}

/// A file as the phone may show it. Text is only ever shown as text and pictures only as pictures. Everything else can be saved.
struct RemoteWorkflowFile: Encodable {
    static let largest = 10_000_000
    private static let pictures = ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp", "heic": "image/heic"]

    let name: String
    let text: String?
    let picture: String?
    let data: Data

    init(_ file: TeamWorkflow.File, at url: URL) throws {
        guard file.size <= Self.largest else { throw URLError(.dataLengthExceedsMaximum) }
        let data = try Data(contentsOf: url)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == file.sha else { throw URLError(.cannotDecodeContentData) }
        name = file.name
        picture = Self.pictures[url.pathExtension.lowercased()]
        text = picture == nil && data.count <= 200_000 && !data.contains(0) ? String(data: data, encoding: .utf8) : nil
        self.data = data
    }
}

extension TeamWorkflow {
    enum RemoteDecision: String, Decodable { case approve, reject, accept, sendBack }

    /// Only for a step that still is what the phone showed.
    mutating func decide(_ decision: RemoteDecision, step id: UUID, stamp: String, reason: String?) throws {
        guard let shown = RemoteWorkflowStep.all(self).first(where: { $0.id == id }), shown.stamp == stamp, shown.decision != nil else { throw AgentRunError.wrongSession }
        switch decision {
        case .approve, .reject: try decide(id, allow: decision == .approve)
        case .accept: try accept(id)
        case .sendBack:
            let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            try sendBack(id, reason: reason.isEmpty && shown.failed ? shown.verdict ?? "" : reason)
        }
    }
}
