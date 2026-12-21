import Foundation

/// ACP v1 options are opaque identifiers. A label never conveys authority.
struct ACPChoice {
    let permit: String
    let reject: String?

    init?(_ raw: Any?) {
        guard let rows = raw as? [AgentJSON] else { return nil }
        var ids = Set<String>()
        var actions = [String: String]()
        for row in rows {
            guard let id = row["optionId"] as? String, !id.isEmpty, ids.insert(id).inserted,
                  let kind = row["kind"] as? String else { return nil }
            if kind == "allow_once" || kind == "reject_once" {
                guard actions.updateValue(id, forKey: kind) == nil else { return nil }
            }
        }
        guard let permit = actions["allow_once"] else { return nil }
        self.permit = permit
        reject = actions["reject_once"]
    }
}

/// A nil body means that no interactive grant can be offered.
struct CodexReview {
    let name: String
    let body: String?
    let yes: AgentJSON
    let no: AgentJSON

    static func prepare(_ method: String, _ payload: AgentJSON, patch: String?) throws -> Self? {
        let file = method == "item/fileChange/requestApproval"
        if method == "item/permissions/requestApproval" {
            guard let grant = payload["permissions"] as? AgentJSON, !grant.isEmpty else { return nil }
            func scoped(_ value: AgentJSON) -> AgentJSON { ["scope": "turn", "permissions": value] }
            return try Self(name: "Permissions", body: AgentPermissionChannel.pretty(grant),
                            yes: scoped(grant), no: scoped([:]))
        }
        guard file || method == "item/commandExecution/requestApproval" else { return nil }
        let offered = payload["availableDecisions"]
        let choices = (offered as? [Any] ?? []).compactMap { $0 as? String }
        let implicit = offered == nil || offered is NSNull
        var body: String?
        if implicit || choices.contains("accept") {
            if file {
                body = patch
            } else {
                let command = (payload["command"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let network = payload["networkApprovalContext"] as? AgentJSON
                if command?.isEmpty == false || network?.isEmpty == false {
                    let display = payload.filter { ["command", "environmentId", "networkApprovalContext"].contains($0.key) }
                    body = try AgentPermissionChannel.pretty(display)
                }
            }
        }
        return Self(name: file ? "Diff" : "Shell", body: body, yes: ["decision": "accept"],
                    no: ["decision": implicit || choices.contains("decline") ? "decline" : "cancel"])
    }
}

struct PatchReview: Decodable {
    struct Operation: Decodable {
        let type: String
        let movePath: String?
    }
    let kind: Operation
    let path: String
    let diff: String?

    static func render(_ value: Any?) -> String {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let rows = value as? [AgentJSON], !rows.isEmpty,
              let bytes = try? JSONSerialization.data(withJSONObject: rows),
              let entries = try? decoder.decode([Self].self, from: bytes) else { return "" }
        // A numbered index keeps every target visible before any lengthy hunks.
        // Quoted names distinguish literal arrows or whitespace from the UI.
        var index = [String]()
        var hunks = [String]()
        for (offset, file) in entries.enumerated() {
            let names = [file.path, file.kind.movePath].compactMap { $0 }
            guard ["update", "add", "delete"].contains(file.kind.type),
                  names.allSatisfy({ !$0.isEmpty && !$0.contains(where: \.isNewline) && PromptText.clean($0) == $0 })
            else { return "" }
            let number = "#\(offset + 1)"
            let target = names.map { String(reflecting: $0) }.joined(separator: " → ")
            index.append("\(number)  \(file.kind.type.uppercased())  \(target)")
            if let diff = file.diff, !diff.isEmpty {
                hunks.append("── \(number) ──\n" + PromptText.clean(diff))
            }
        }
        return ([index.joined(separator: "\n")] + hunks).joined(separator: "\n\n")
    }
}
