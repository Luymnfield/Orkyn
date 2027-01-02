import Foundation

extension ToolulaDatabase {
    /// Scheduled runs that failed since the last run that worked. Cancelled, manual and requested runs do not count.
    public func scheduledFailures(bot id: String) throws -> Int {
        Int(try db.query("""
            SELECT COUNT(*) AS n FROM bot_runs WHERE bot_id=? AND status='failed' AND trigger_reason IN ('interval','cron','heartbeat')
              AND finished_at > COALESCE((SELECT MAX(finished_at) FROM bot_runs WHERE bot_id=? AND status='completed'), 0)
            """, [.text(id), .text(id)]).first?.int("n") ?? 0)
    }

    /// Call after a failed run is saved. Pauses the Bot at every third scheduled failure in a row, as jobs do,
    /// so a Bot that the owner resumes gets three new tries. Returns what to tell the owner.
    public func restAfterFailures(_ run: BotRunRecord) throws -> String? {
        let limit = Positions.failuresBeforePause
        guard run.status == .failed, ["interval", "cron", "heartbeat"].contains(run.triggerReason),
              let bot = try getBot(selector: run.botId), bot.enabled, bot.scheduleKind != .manual else { return nil }
        let failures = try scheduledFailures(bot: bot.id)
        guard failures > 0, failures % limit == 0,
              try db.run("UPDATE bots SET enabled=0,next_run_at=NULL,updated_at=? WHERE id=? AND enabled=1",
                         [.double(Date().timeIntervalSince1970), .text(bot.id)]) == 1 else { return nil }
        return String(localized: "\(bot.name) 连续失败 \(failures) 次，已暂停")
    }
}
