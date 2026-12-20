import Foundation
import Darwin

/// Different project registrations may reach the same checkout through symlinks.
enum CheckoutIdentity: Hashable {
    case physical(dev_t, ino_t)
    case missing(String)

    init(_ path: String) {
        var info = stat()
        if stat(path, &info) == 0 { self = .physical(info.st_dev, info.st_ino) }
        else { self = .missing(path) }
    }
}

extension ToolulaDatabase {
    /// Both queues read occupancy and publish their own claim in the same BEGIN IMMEDIATE transaction.
    func occupiedCheckouts() throws -> Set<CheckoutIdentity> {
        let rows = try db.query("""
            SELECT w.path FROM agent_turns t JOIN agent_sessions s ON t.session_id=s.id
            JOIN worktrees w ON w.id=s.worktree_id WHERE t.owner_pid IS NOT NULL
            UNION
            SELECT w.path FROM bot_runs b JOIN runtime_jobs j ON j.run_id=b.id
            JOIN worktrees w ON w.id=b.worktree_id WHERE b.status='running'
            """)
        return try gitCheckouts().union(rows.compactMap { $0.string("path").map(CheckoutIdentity.init) })
    }

    func gitCheckouts() throws -> Set<CheckoutIdentity> {
        var occupied = Set<CheckoutIdentity>()
        for row in try db.query("SELECT * FROM git_operations") {
            guard let token = row.string("token"), let path = row.string("path"),
                  let pid = row.int("owner_pid").flatMap(Int32.init(exactly:)), pid > 0 else { continue }
            if kill(pid, 0) != 0 && errno == ESRCH {
                try db.run("DELETE FROM git_operations WHERE token=?", [.text(token)])
            } else { occupied.insert(CheckoutIdentity(path)) }
        }
        return occupied
    }
}
