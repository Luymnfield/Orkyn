import Foundation
import ToolulaCore

/// One snapshot for the task list and the team cards. Read only open requests and recent results.
struct PositionWork: Identifiable {
    let id: String
    let position: Position
    let title: String
    let detail: String
    let updated: Date
    let review: Bool
    let running: Bool
    let done: Bool

    static func load(_ store: ToolulaDatabase, positions: [Position]) throws -> [Self] {
        guard !positions.isEmpty else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: positions.map { ($0.id, $0) })
        let rows = try store.db.query("""
            WITH tasks AS (
              SELECT *, ROW_NUMBER() OVER (PARTITION BY position_id,status ORDER BY updated_at DESC,id DESC) AS rank
              FROM position_tasks WHERE status IN ('todo','doing','done')
            )
            SELECT 'proposal-' || id AS key, position_id, title, substr(reason,1,300) AS detail, status, created_at AS stamp
              FROM position_proposals WHERE status='pending'
            UNION ALL
            SELECT 'task-' || id, position_id, title, substr(CASE WHEN result='' THEN detail ELSE result END,1,300), status, updated_at
              FROM tasks WHERE status!='done' OR rank<=3
            ORDER BY stamp DESC, key DESC
            """)
        return rows.compactMap { row in
            guard let key = row.string("key"), let position = byID[row.string("position_id") ?? ""],
                  let title = row.string("title"), let status = row.string("status") else { return nil }
            return Self(id: "position-" + key, position: position, title: title, detail: row.string("detail") ?? "",
                        updated: Date(timeIntervalSince1970: row.double("stamp") ?? 0),
                        review: status == "pending", running: status == "doing", done: status == "done")
        }
    }
}
