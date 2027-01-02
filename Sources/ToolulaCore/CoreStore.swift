import Foundation

/// Central SQLite + FTS5 persistence store for Orkyn.
/// Replaces flat monolithic JSON lookups for workspaces, memory, and full-text conversation search,
/// while preserving compatibility with legacy `~/Toolula` JSON files.
public final class ToolulaDatabase: @unchecked Sendable {
    public let db: SQLiteDB
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(path: String) throws {
        self.db = try SQLiteDB(path: path)
        try migrate()
    }

    /// Databases live at `<root>/Data/toolula-core.sqlite`.
    var layout: CorePathLayout {
        CorePathLayout(root: URL(fileURLWithPath: db.path).deletingLastPathComponent().deletingLastPathComponent())
    }

    public convenience init(layout: CorePathLayout = .default) throws {
        try layout.ensureDirectories()
        try self.init(path: layout.database.path)
    }

    // MARK: - Schema Migration

    private func migrate() throws {
        let version = try db.userVersion
        if version < 1 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS projects (
                    id TEXT PRIMARY KEY,
                    name TEXT NOT NULL,
                    root_path TEXT NOT NULL UNIQUE,
                    kind TEXT NOT NULL,
                    default_base_ref TEXT,
                    worktree_base_path TEXT,
                    hidden INTEGER NOT NULL DEFAULT 0,
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                );

                CREATE TABLE IF NOT EXISTS worktrees (
                    id TEXT PRIMARY KEY,
                    project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
                    name TEXT NOT NULL,
                    display_name TEXT,
                    path TEXT NOT NULL UNIQUE,
                    branch TEXT,
                    base_ref TEXT,
                    parent_worktree_id TEXT,
                    status TEXT NOT NULL DEFAULT 'idle',
                    comment TEXT,
                    unread INTEGER NOT NULL DEFAULT 0,
                    linked_refs_json TEXT NOT NULL DEFAULT '[]',
                    is_main INTEGER NOT NULL DEFAULT 0,
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_worktrees_project ON worktrees(project_id);
                CREATE INDEX IF NOT EXISTS idx_worktrees_parent ON worktrees(parent_worktree_id);

                CREATE TABLE IF NOT EXISTS conversations (
                    id TEXT PRIMARY KEY,
                    title TEXT NOT NULL,
                    model TEXT NOT NULL,
                    worktree_id TEXT REFERENCES worktrees(id) ON DELETE SET NULL,
                    work_dir TEXT NOT NULL,
                    message_count INTEGER NOT NULL DEFAULT 0,
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_conversations_worktree ON conversations(worktree_id);
                CREATE INDEX IF NOT EXISTS idx_conversations_updated ON conversations(updated_at DESC);

                CREATE TABLE IF NOT EXISTS messages (
                    id TEXT PRIMARY KEY,
                    conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                    seq INTEGER NOT NULL,
                    role TEXT NOT NULL,
                    text TEXT NOT NULL,
                    reasoning TEXT NOT NULL DEFAULT '',
                    tool_name TEXT
                );
                CREATE INDEX IF NOT EXISTS idx_messages_conv ON messages(conversation_id, seq);

                CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
                    conversation_id UNINDEXED,
                    message_id UNINDEXED,
                    title,
                    body,
                    tokenize='trigram'
                );

                CREATE TABLE IF NOT EXISTS memories (
                    id TEXT PRIMARY KEY,
                    short_id TEXT NOT NULL,
                    text TEXT NOT NULL UNIQUE,
                    created_at REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_memories_created ON memories(created_at DESC);
                """)
                try db.setUserVersion(1)
            }
        }
        if version < 2 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS workspace_layouts (
                    worktree_id TEXT PRIMARY KEY REFERENCES worktrees(id) ON DELETE CASCADE,
                    layout_json TEXT NOT NULL,
                    updated_at REAL NOT NULL
                );

                CREATE TABLE IF NOT EXISTS browser_profiles (
                    id TEXT PRIMARY KEY,
                    name TEXT NOT NULL,
                    created_at REAL NOT NULL
                );

                CREATE TABLE IF NOT EXISTS browser_annotations (
                    id TEXT PRIMARY KEY,
                    page_id TEXT NOT NULL,
                    url TEXT NOT NULL,
                    note TEXT NOT NULL,
                    selector TEXT,
                    sent INTEGER NOT NULL DEFAULT 0,
                    created_at REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_browser_annotations_page ON browser_annotations(page_id, sent);
                """)
                try db.run("""
                INSERT OR IGNORE INTO browser_profiles (id, name, created_at)
                VALUES ('default', 'Default', ?);
                """, [.double(Date().timeIntervalSince1970)])
                try db.setUserVersion(2)
            }
        }
        if version < 3 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS fleet_runs (
                    id TEXT PRIMARY KEY,
                    title TEXT NOT NULL,
                    prompt TEXT NOT NULL,
                    project_id TEXT NOT NULL,
                    parent_worktree_id TEXT NOT NULL,
                    strategy TEXT NOT NULL DEFAULT 'race',
                    status TEXT NOT NULL DEFAULT 'running',
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_fleet_runs_updated ON fleet_runs(updated_at DESC);

                CREATE TABLE IF NOT EXISTS fleet_workers (
                    id TEXT PRIMARY KEY,
                    run_id TEXT NOT NULL REFERENCES fleet_runs(id) ON DELETE CASCADE,
                    name TEXT NOT NULL,
                    role TEXT NOT NULL,
                    runner TEXT NOT NULL,
                    model_id TEXT NOT NULL DEFAULT '',
                    worktree_id TEXT NOT NULL,
                    branch TEXT,
                    terminal_handle TEXT,
                    conversation_id TEXT,
                    status TEXT NOT NULL DEFAULT 'queued',
                    summary TEXT NOT NULL DEFAULT '',
                    changed_file_count INTEGER NOT NULL DEFAULT 0,
                    additions INTEGER NOT NULL DEFAULT 0,
                    deletions INTEGER NOT NULL DEFAULT 0,
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_fleet_workers_run ON fleet_workers(run_id);

                CREATE TABLE IF NOT EXISTS agent_mailbox (
                    id TEXT PRIMARY KEY,
                    run_id TEXT NOT NULL REFERENCES fleet_runs(id) ON DELETE CASCADE,
                    worker_id TEXT,
                    worktree_id TEXT,
                    from_name TEXT NOT NULL,
                    to_name TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    title TEXT NOT NULL,
                    body TEXT NOT NULL,
                    resolved INTEGER NOT NULL DEFAULT 0,
                    resolution TEXT,
                    created_at REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_agent_mailbox_unresolved ON agent_mailbox(resolved, created_at DESC);
                """)
                try db.setUserVersion(3)
            }
        }
        if version < 4 {
            try db.transaction {
                try db.exec("""
                -- Rebuild agent_mailbox without hard FK on fleet_runs so both Fleet runs and Bot runs can post Needs-You & result cards.
                CREATE TABLE IF NOT EXISTS agent_mailbox_v4 (
                    id TEXT PRIMARY KEY,
                    run_id TEXT NOT NULL,
                    worker_id TEXT,
                    worktree_id TEXT,
                    from_name TEXT NOT NULL,
                    to_name TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    title TEXT NOT NULL,
                    body TEXT NOT NULL,
                    resolved INTEGER NOT NULL DEFAULT 0,
                    resolution TEXT,
                    created_at REAL NOT NULL
                );
                INSERT OR IGNORE INTO agent_mailbox_v4
                SELECT id, run_id, worker_id, worktree_id, from_name, to_name, kind, title, body, resolved, resolution, created_at
                FROM agent_mailbox;
                DROP TABLE IF EXISTS agent_mailbox;
                ALTER TABLE agent_mailbox_v4 RENAME TO agent_mailbox;
                CREATE INDEX IF NOT EXISTS idx_agent_mailbox_unresolved ON agent_mailbox(resolved, created_at DESC);

                CREATE TABLE IF NOT EXISTS bots (
                    id TEXT PRIMARY KEY,
                    name TEXT NOT NULL,
                    role TEXT NOT NULL,
                    preamble TEXT NOT NULL,
                    project_id TEXT,
                    worktree_id TEXT,
                    runner TEXT NOT NULL DEFAULT 'pelorus',
                    model_id TEXT NOT NULL DEFAULT '',
                    schedule_kind TEXT NOT NULL DEFAULT 'manual',
                    interval_minutes INTEGER NOT NULL DEFAULT 60,
                    cron_expression TEXT NOT NULL DEFAULT '0 9 * * 1-5',
                    workspace_mode TEXT NOT NULL DEFAULT 'new-per-run',
                    heartbeat_seconds INTEGER NOT NULL DEFAULT 300,
                    auto_approve INTEGER NOT NULL DEFAULT 0,
                    enabled INTEGER NOT NULL DEFAULT 1,
                    memory_journal TEXT NOT NULL DEFAULT '',
                    connectors_json TEXT NOT NULL DEFAULT '[]',
                    last_run_at REAL,
                    next_run_at REAL,
                    last_heartbeat_at REAL,
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_bots_updated ON bots(updated_at DESC);

                CREATE TABLE IF NOT EXISTS bot_runs (
                    id TEXT PRIMARY KEY,
                    bot_id TEXT NOT NULL REFERENCES bots(id) ON DELETE CASCADE,
                    trigger_reason TEXT NOT NULL DEFAULT 'manual',
                    worktree_id TEXT,
                    branch TEXT,
                    terminal_handle TEXT,
                    conversation_id TEXT,
                    status TEXT NOT NULL DEFAULT 'queued',
                    summary TEXT NOT NULL DEFAULT '',
                    changed_file_count INTEGER NOT NULL DEFAULT 0,
                    additions INTEGER NOT NULL DEFAULT 0,
                    deletions INTEGER NOT NULL DEFAULT 0,
                    started_at REAL NOT NULL,
                    finished_at REAL
                );
                CREATE INDEX IF NOT EXISTS idx_bot_runs_bot ON bot_runs(bot_id, started_at DESC);
                """)
                try db.setUserVersion(4)
            }
        }
        if version < 5 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS connector_events (
                    id TEXT PRIMARY KEY,
                    kind TEXT NOT NULL,
                    target TEXT NOT NULL DEFAULT '',
                    event_name TEXT NOT NULL DEFAULT '',
                    summary TEXT NOT NULL DEFAULT '',
                    matched_bot_ids_json TEXT NOT NULL DEFAULT '[]',
                    created_at REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_connector_events_created ON connector_events(created_at DESC);
                """)
                try db.setUserVersion(5)
            }
        }
        if version < 6 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS runtime_jobs (
                    run_id TEXT PRIMARY KEY REFERENCES bot_runs(id) ON DELETE CASCADE,
                    prompt TEXT NOT NULL,
                    project_id TEXT NOT NULL,
                    runner TEXT NOT NULL,
                    workspace_mode TEXT NOT NULL,
                    owner_pid INTEGER,
                    cancel_requested INTEGER NOT NULL DEFAULT 0,
                    exit_code INTEGER
                );
                """)
                try db.setUserVersion(6)
            }
        }
        if version < 7 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS agent_sessions (
                    id TEXT PRIMARY KEY,
                    worktree_id TEXT NOT NULL REFERENCES worktrees(id) ON DELETE CASCADE,
                    provider TEXT NOT NULL,
                    title TEXT NOT NULL,
                    updated_at REAL NOT NULL,
                    transcript TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_agent_recent ON agent_sessions(worktree_id, updated_at DESC);
                """)
                try db.setUserVersion(7)
            }
        }
        if version < 8 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS agent_turns (
                    session_id TEXT PRIMARY KEY REFERENCES agent_sessions(id) ON DELETE CASCADE,
                    turn_id TEXT NOT NULL UNIQUE,
                    owner_pid INTEGER,
                    cancel_requested INTEGER NOT NULL DEFAULT 0
                );
                """)
                try db.setUserVersion(8)
            }
        }
        if version < 9 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS agent_reviews (
                    id TEXT PRIMARY KEY,
                    session_id TEXT NOT NULL REFERENCES agent_sessions(id) ON DELETE CASCADE,
                    turn_id TEXT NOT NULL,
                    provider_key TEXT,
                    directory TEXT NOT NULL,
                    tool TEXT NOT NULL,
                    detail TEXT NOT NULL,
                    context TEXT NOT NULL DEFAULT '',
                    decision INTEGER,
                    UNIQUE(turn_id, provider_key)
                );
                CREATE UNIQUE INDEX IF NOT EXISTS agent_preflight ON agent_reviews(session_id) WHERE provider_key IS NULL;
                CREATE TRIGGER IF NOT EXISTS clear_turn_reviews AFTER DELETE ON agent_turns
                    BEGIN DELETE FROM agent_reviews WHERE turn_id=OLD.turn_id; END;
                """)
                try db.setUserVersion(9)
            }
        }
        if version < 10 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS fleet_plans (
                    id TEXT PRIMARY KEY,
                    parent_id TEXT NOT NULL REFERENCES worktrees(id) ON DELETE CASCADE,
                    run_id TEXT UNIQUE REFERENCES fleet_runs(id) ON DELETE CASCADE,
                    payload TEXT NOT NULL
                );
                CREATE UNIQUE INDEX IF NOT EXISTS fleet_drafts ON fleet_plans(parent_id) WHERE run_id IS NULL;
                """)
                try db.setUserVersion(10)
            }
        }
        if version < 11 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS fleet_receipts (
                    worker_id TEXT PRIMARY KEY REFERENCES fleet_workers(id) ON DELETE CASCADE,
                    head TEXT NOT NULL,
                    summary TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS fleet_advances (
                    run_id TEXT PRIMARY KEY REFERENCES fleet_plans(id) ON DELETE CASCADE,
                    ticket TEXT UNIQUE NOT NULL,
                    owner_pid INTEGER,
                    error TEXT
                );
                """)
                try db.setUserVersion(11)
            }
        }
        if version < 12 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS fleet_checks (
                    id TEXT PRIMARY KEY,
                    worker_id TEXT NOT NULL REFERENCES fleet_workers(id) ON DELETE CASCADE,
                    state TEXT NOT NULL,
                    owner_pid INTEGER,
                    payload TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS fleet_checks_worker ON fleet_checks(worker_id);
                CREATE INDEX IF NOT EXISTS fleet_checks_state ON fleet_checks(state);
                """)
                try db.setUserVersion(12)
            }
        }
        if version < 13 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS fleet_usage (
                    worker_id TEXT NOT NULL REFERENCES fleet_workers(id) ON DELETE CASCADE,
                    request_id TEXT NOT NULL,
                    review INTEGER NOT NULL,
                    payload TEXT NOT NULL,
                    PRIMARY KEY(worker_id,request_id,review)
                );
                """)
                try db.setUserVersion(13)
            }
        }
        if version < 14 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS claude_accounts (
                    id TEXT PRIMARY KEY, label TEXT NOT NULL COLLATE NOCASE UNIQUE,
                    kind TEXT NOT NULL, enabled INTEGER NOT NULL DEFAULT 1,
                    depleted INTEGER NOT NULL DEFAULT 0, priority INTEGER NOT NULL DEFAULT 0
                );
                CREATE TABLE IF NOT EXISTS claude_routing (
                    id INTEGER PRIMARY KEY CHECK (id=1), managed INTEGER NOT NULL DEFAULT 0,
                    automatic INTEGER NOT NULL DEFAULT 0, cloud INTEGER NOT NULL DEFAULT 0
                );
                INSERT OR IGNORE INTO claude_routing(id) VALUES (1);
                """)
                try db.setUserVersion(14)
            }
        }
        if version < 15 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS git_operations (
                    token TEXT PRIMARY KEY, path TEXT NOT NULL, owner_pid INTEGER NOT NULL
                );
                """)
                try db.setUserVersion(15)
            }
        }
        if version < 16 {
            try db.transaction {
                for (table, field, type) in [
                    ("claude_accounts", "retry_at", "REAL"),
                    ("agent_turns", "waiting_credit", "INTEGER NOT NULL DEFAULT 0"),
                    ("runtime_jobs", "waiting_credit", "INTEGER NOT NULL DEFAULT 0"),
                    ("runtime_jobs", "credit_checkout", "TEXT")
                ] {
                    if try !db.query("PRAGMA table_info(\(table))").contains(where: { $0.string("name") == field }) {
                        try db.exec("ALTER TABLE \(table) ADD COLUMN \(field) \(type)")
                    }
                }
                try db.setUserVersion(16)
            }
        }
        if version < 17 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS linear_sessions (
                    session_id TEXT PRIMARY KEY REFERENCES agent_sessions(id) ON DELETE CASCADE,
                    issue_id TEXT NOT NULL,
                    identifier TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_linear_issue ON linear_sessions(issue_id);
                """)
                try db.setUserVersion(17)
            }
        }
        if version < 18 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS bot_memory_runs (
                    run_id TEXT PRIMARY KEY REFERENCES bot_runs(id) ON DELETE CASCADE,
                    project_id TEXT, worktree_id TEXT
                );
                INSERT OR IGNORE INTO bot_memory_runs
                    SELECT r.id,b.project_id,b.worktree_id FROM bot_runs r JOIN bots b ON r.bot_id=b.id;
                CREATE TRIGGER IF NOT EXISTS track_bot_memory AFTER INSERT ON bot_runs BEGIN
                    INSERT INTO bot_memory_runs SELECT NEW.id,project_id,worktree_id FROM bots WHERE id=NEW.bot_id;
                END;
                CREATE TABLE IF NOT EXISTS bot_journals (
                    bot_id TEXT REFERENCES bots(id) ON DELETE CASCADE,
                    project_id TEXT NOT NULL, worktree_id TEXT NOT NULL, journal TEXT NOT NULL,
                    PRIMARY KEY(bot_id,project_id,worktree_id)
                );
                CREATE TRIGGER IF NOT EXISTS switch_bot_journal AFTER UPDATE OF project_id,worktree_id ON bots
                WHEN OLD.project_id IS NOT NEW.project_id OR OLD.worktree_id IS NOT NEW.worktree_id BEGIN
                    INSERT INTO bot_journals VALUES (OLD.id,quote(OLD.project_id),quote(OLD.worktree_id),OLD.memory_journal)
                        ON CONFLICT DO UPDATE SET journal=excluded.journal;
                    UPDATE bots SET memory_journal=coalesce((SELECT journal FROM bot_journals WHERE bot_id=NEW.id
                        AND project_id=quote(NEW.project_id) AND worktree_id=quote(NEW.worktree_id)), '') WHERE id=NEW.id;
                END;
                """)
                try db.setUserVersion(18)
            }
        }
        if version < 19 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS bot_team (
                    source TEXT NOT NULL REFERENCES bots(id) ON DELETE CASCADE,
                    target TEXT NOT NULL REFERENCES bots(id) ON DELETE CASCADE,
                    PRIMARY KEY(source,target), CHECK(source != target)
                );
                CREATE TRIGGER IF NOT EXISTS reset_bot_team AFTER UPDATE OF project_id,worktree_id,runner,workspace_mode ON bots
                WHEN OLD.project_id IS NOT NEW.project_id OR OLD.worktree_id IS NOT NEW.worktree_id
                  OR OLD.runner IS NOT NEW.runner OR OLD.workspace_mode IS NOT NEW.workspace_mode BEGIN
                    DELETE FROM bot_team WHERE source=NEW.id OR target=NEW.id;
                END;
                -- Retain the origin even if the supervisor is removed. An orphan must never become a regular job.
                CREATE TABLE IF NOT EXISTS bot_delegations (
                    parent TEXT NOT NULL, child TEXT PRIMARY KEY REFERENCES bot_runs(id) ON DELETE CASCADE,
                    task TEXT NOT NULL, previous TEXT UNIQUE
                );
                CREATE INDEX IF NOT EXISTS idx_delegations_parent ON bot_delegations(parent);
                CREATE TRIGGER IF NOT EXISTS relay_bot_result AFTER UPDATE OF status ON bot_runs
                WHEN NEW.status IN ('completed','failed','cancelled') AND NEW.status != OLD.status BEGIN
                    INSERT OR IGNORE INTO agent_mailbox(id,run_id,worktree_id,from_name,to_name,kind,title,body,resolved,created_at)
                    SELECT 'relay_'||NEW.id,d.parent,NEW.worktree_id,t.name,s.name,'result',
                           t.name||' · '||NEW.status||' · '||NEW.id,
                           CASE WHEN NEW.status='cancelled' THEN d.task ELSE NEW.summary END,1,NEW.finished_at
                    FROM bot_delegations d JOIN bot_runs p ON p.id=d.parent
                    JOIN bots s ON s.id=p.bot_id JOIN bots t ON t.id=NEW.bot_id WHERE d.child=NEW.id;
                END;
                """)
                try db.setUserVersion(19)
            }
        }
        if version < 20 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS github_triggers (
                    repo TEXT PRIMARY KEY COLLATE NOCASE, secret TEXT NOT NULL,
                    allowed TEXT NOT NULL DEFAULT '[]', command TEXT NOT NULL DEFAULT '/orkyn',
                    auto_reply INTEGER NOT NULL DEFAULT 0, created_at REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS github_deliveries (id TEXT PRIMARY KEY, received_at REAL NOT NULL);
                CREATE TABLE IF NOT EXISTS github_threads (
                    run_id TEXT PRIMARY KEY REFERENCES bot_runs(id) ON DELETE CASCADE,
                    bot_id TEXT NOT NULL, repo TEXT NOT NULL, number INTEGER NOT NULL, comment_id INTEGER NOT NULL,
                    author TEXT NOT NULL, title TEXT NOT NULL DEFAULT '', pull INTEGER NOT NULL DEFAULT 0,
                    previous TEXT UNIQUE, reply TEXT NOT NULL DEFAULT 'none',
                    body TEXT, url TEXT, error TEXT, updated_at REAL
                );
                CREATE UNIQUE INDEX IF NOT EXISTS idx_github_comment ON github_threads(comment_id, bot_id) WHERE previous IS NULL;
                -- Covers the background worker and in-app runs alike. A draft is never published here.
                CREATE TRIGGER IF NOT EXISTS draft_github_reply AFTER UPDATE OF status ON bot_runs
                WHEN NEW.status IN ('completed','failed','cancelled') AND NEW.status != OLD.status BEGIN
                    UPDATE github_threads SET
                        reply = CASE WHEN NEW.status='cancelled' THEN 'dismissed' ELSE 'draft' END,
                        body = (SELECT '**Orkyn · '||b.name||'** · '||NEW.status FROM bots b WHERE b.id=NEW.bot_id)
                               ||char(10)||char(10)||NEW.summary,
                        updated_at = NEW.finished_at
                    WHERE run_id=NEW.id AND reply='none';
                END;
                """)
                try db.setUserVersion(20)
            }
        }
        if version < 21 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS chat_triggers (
                    platform TEXT NOT NULL, channel TEXT NOT NULL, label TEXT NOT NULL DEFAULT '',
                    allowed TEXT NOT NULL DEFAULT '[]', command TEXT NOT NULL DEFAULT '!orkyn',
                    auto_reply INTEGER NOT NULL DEFAULT 0, created_at REAL NOT NULL,
                    PRIMARY KEY (platform, channel)
                );
                CREATE TABLE IF NOT EXISTS chat_threads (
                    run_id TEXT PRIMARY KEY REFERENCES bot_runs(id) ON DELETE CASCADE,
                    bot_id TEXT NOT NULL, platform TEXT NOT NULL, workspace TEXT NOT NULL DEFAULT '',
                    channel TEXT NOT NULL, message_id TEXT NOT NULL, thread_id TEXT NOT NULL,
                    author TEXT NOT NULL, author_name TEXT NOT NULL DEFAULT '', excerpt TEXT NOT NULL DEFAULT '',
                    previous TEXT UNIQUE, reply TEXT NOT NULL DEFAULT 'none',
                    body TEXT, url TEXT, error TEXT, updated_at REAL
                );
                CREATE UNIQUE INDEX IF NOT EXISTS idx_chat_message ON chat_threads(platform, message_id, bot_id) WHERE previous IS NULL;
                CREATE TRIGGER IF NOT EXISTS draft_chat_reply AFTER UPDATE OF status ON bot_runs
                WHEN NEW.status IN ('completed','failed','cancelled') AND NEW.status != OLD.status BEGIN
                    UPDATE chat_threads SET
                        reply = CASE WHEN NEW.status='cancelled' THEN 'dismissed' ELSE 'draft' END,
                        body = (SELECT 'Orkyn · '||b.name||' · '||NEW.status FROM bots b WHERE b.id=NEW.bot_id)
                               ||char(10)||char(10)||NEW.summary,
                        updated_at = NEW.finished_at
                    WHERE run_id=NEW.id AND reply='none';
                END;
                """)
                try db.setUserVersion(21)
            }
        }
        if version < 22 {
            try db.transaction {
                if try !db.query("PRAGMA table_info(bots)").contains(where: { $0.string("name") == "species" }) {
                    try db.exec("ALTER TABLE bots ADD COLUMN species TEXT;")
                }
                try db.setUserVersion(22)
            }
        }
        if version < 23 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS pod_settings (
                    bot_id TEXT PRIMARY KEY REFERENCES bots(id) ON DELETE CASCADE, json TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS pod_log (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    bot_id TEXT NOT NULL REFERENCES bots(id) ON DELETE CASCADE,
                    at REAL NOT NULL, text TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_pod_log ON pod_log(bot_id, id);
                CREATE TABLE IF NOT EXISTS quota_holds (
                    run_id TEXT PRIMARY KEY REFERENCES bot_runs(id) ON DELETE CASCADE,
                    label TEXT NOT NULL, used REAL NOT NULL, resets_at REAL, held_at REAL NOT NULL
                );
                """)
                try db.setUserVersion(23)
            }
        }
        if version < 24 {
            try db.transaction {
                if try !db.query("PRAGMA table_info(runtime_jobs)").contains(where: { $0.string("name") == "credit_session" }) {
                    try db.exec("ALTER TABLE runtime_jobs ADD COLUMN credit_session TEXT")
                }
                try db.setUserVersion(24)
            }
        }
        if version < 25 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS agent_limits (
                    id INTEGER PRIMARY KEY CHECK(id=1), capacity INTEGER NOT NULL
                );
                INSERT OR IGNORE INTO agent_limits(id,capacity) VALUES (1,\(AgentRuntime.defaultCapacity));
                """)
                try db.setUserVersion(25)
            }
        }
        if version < 26 {
            try db.transaction {
                try db.exec(Positions.schema)
                try db.setUserVersion(26)
            }
        } else if try db.query("SELECT 1 FROM pragma_table_info('position_proposals') WHERE name='file_hash'").isEmpty,
                  try db.query("SELECT 1 FROM sqlite_master WHERE type='table' AND name='positions'").isEmpty
                    || db.query("SELECT 1 FROM positions LIMIT 1").isEmpty {
            // Unreleased builds made version 26 with fewer columns, or 27 without these tables. Nothing is stored yet, so make them again.
            try db.transaction {
                for table in ["position_comments", "position_metrics", "position_notes", "position_proposals", "position_shifts", "position_tasks", "positions"] {
                    try db.exec("DROP TABLE IF EXISTS \(table);")
                }
                try db.exec(Positions.schema)
            }
        }
        if version < 27 {
            try db.transaction {
                try db.exec(Orchestration.schema)
                try db.setUserVersion(27)
            }
        }
        // By column: the tables above may just have been made again.
        if try db.query("SELECT 1 FROM pragma_table_info('position_proposals') WHERE name='reply_to'").isEmpty {
            try db.transaction { try db.exec(Positions.replySchema) }
        }
        if version < 28 { try db.setUserVersion(28) }
        if version < 29 {
            try db.transaction {
                try db.exec(AgentRuntime.queueSchema)
                for (table, column, type) in [("agent_reviews", "answer", "TEXT"), ("agent_limits", "keep_awake", "INTEGER NOT NULL DEFAULT 1")]
                where try !db.query("PRAGMA table_info(\(table))").contains(where: { $0.string("name") == column }) {
                    try db.exec("ALTER TABLE \(table) ADD COLUMN \(column) \(type)")
                }
                try db.setUserVersion(29)
            }
        }
        if version < 30 {
            try db.transaction {
                try db.exec(Self.setupSchema)
                try db.setUserVersion(30)
            }
        }
        if version < 31 {
            try db.transaction {
                if try db.query("SELECT 1 FROM pragma_table_info('position_tasks') WHERE name='sender'").isEmpty {
                    try db.exec("ALTER TABLE position_tasks ADD COLUMN sender TEXT NOT NULL DEFAULT ''")
                }
                try db.setUserVersion(31)
            }
        }
        if version < 32 {
            try db.transaction {
                try db.exec(Self.githubRepairSchema)
                try db.setUserVersion(32)
            }
        }
        if version < 33 {
            try db.transaction {
                try db.exec(Positions.eventSchema)
                try db.setUserVersion(33)
            }
        }
        if version < 34 {
            try db.transaction {
                if try db.query("SELECT 1 FROM pragma_table_info('agent_limits') WHERE name='autonomy_paused'").isEmpty {
                    try db.exec(ToolulaDatabase.autonomySchema)
                }
                try db.setUserVersion(34)
            }
        }
        if version < 35 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS fleet_checkpoints (
                    worker_id TEXT NOT NULL REFERENCES fleet_workers(id) ON DELETE CASCADE,
                    revision INTEGER NOT NULL,
                    payload TEXT NOT NULL,
                    PRIMARY KEY(worker_id, revision)
                );
                """)
                try db.setUserVersion(35)
            }
        }
        if version < 36 {
            try db.transaction {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS agent_progress (
                    turn_id TEXT PRIMARY KEY,
                    session_id TEXT NOT NULL,
                    worker_id TEXT REFERENCES fleet_workers(id) ON DELETE CASCADE,
                    payload TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS progress_session ON agent_progress(session_id);
                CREATE INDEX IF NOT EXISTS progress_worker ON agent_progress(worker_id) WHERE worker_id IS NOT NULL;
                CREATE TRIGGER IF NOT EXISTS cleanup_session_progress AFTER DELETE ON agent_sessions
                    BEGIN DELETE FROM agent_progress WHERE session_id=OLD.id AND worker_id IS NULL; END;
                CREATE TABLE IF NOT EXISTS project_memory (
                    project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
                    revision INTEGER NOT NULL,
                    body TEXT NOT NULL,
                    updated_at REAL NOT NULL,
                    PRIMARY KEY(project_id, revision)
                );
                """)
                try db.setUserVersion(36)
            }
        }
        if version < 37 {
            try db.transaction {
                if try db.query("SELECT 1 FROM pragma_table_info('agent_turns') WHERE name='reviewed'").isEmpty {
                    try db.exec("ALTER TABLE agent_turns ADD COLUMN reviewed INTEGER NOT NULL DEFAULT 0")
                }
                try db.exec(Self.recoverySchema)
                try db.setUserVersion(37)
            }
        }
        if version < 38 {
            try db.transaction {
                try migrateRecoveriesToMultiHop()
                try db.exec(Self.memoryDismissedSchema)
                try db.setUserVersion(38)
            }
        }
        if version < 39 {
            try db.transaction {
                if try db.query("SELECT 1 FROM pragma_table_info('agent_turns') WHERE name='manual_pause'").isEmpty {
                    try db.exec("ALTER TABLE agent_turns ADD COLUMN manual_pause INTEGER NOT NULL DEFAULT 0")
                }
                try db.setUserVersion(39)
            }
        }
        if version < 40 {
            try db.transaction {
                if try !db.query("PRAGMA table_info(bots)").contains(where: { $0.string("name") == "office" }) {
                    try db.exec("ALTER TABLE bots ADD COLUMN office INTEGER NOT NULL DEFAULT 0")
                }
                try db.setUserVersion(40)
            }
        }
        if version < 41 {
            try db.transaction {
                if try !db.query("PRAGMA table_info(bots)").contains(where: { $0.string("name") == "edits_files" }) {
                    try db.exec("ALTER TABLE bots ADD COLUMN edits_files INTEGER NOT NULL DEFAULT 0")
                }
                try db.setUserVersion(41)
            }
        }
    }

    // MARK: - Projects

    public func upsertProject(_ project: ProjectRecord) throws {
        try db.run("""
        INSERT INTO projects (id, name, root_path, kind, default_base_ref, worktree_base_path, hidden, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            name = excluded.name,
            root_path = excluded.root_path,
            kind = excluded.kind,
            default_base_ref = excluded.default_base_ref,
            worktree_base_path = excluded.worktree_base_path,
            hidden = excluded.hidden,
            updated_at = excluded.updated_at;
        """, [
            .text(project.id),
            .text(project.name),
            .text(project.rootPath),
            .text(project.kind.rawValue),
            project.defaultBaseRef.map(SQLValue.text) ?? .null,
            project.worktreeBasePath.map(SQLValue.text) ?? .null,
            .int(project.hidden ? 1 : 0),
            .double(project.createdAt.timeIntervalSince1970),
            .double(project.updatedAt.timeIntervalSince1970),
        ])
    }

    public func listProjects(includeHidden: Bool = false) throws -> [ProjectRecord] {
        let sql = includeHidden
            ? "SELECT * FROM projects ORDER BY updated_at DESC, name ASC;"
            : "SELECT * FROM projects WHERE hidden = 0 ORDER BY updated_at DESC, name ASC;"
        return try db.query(sql).compactMap(decodeProject)
    }

    public func project(id: String) throws -> ProjectRecord? {
        try db.query("SELECT * FROM projects WHERE id = ?;", [.text(id)]).first.flatMap(decodeProject)
    }

    public func project(rootPath: String) throws -> ProjectRecord? {
        let normalized = URL(fileURLWithPath: rootPath).standardizedFileURL.path
        return try db.query("SELECT * FROM projects WHERE root_path = ?;", [.text(normalized)]).first.flatMap(decodeProject)
    }

    private func decodeProject(_ row: SQLRow) -> ProjectRecord? {
        guard let id = row.string("id"),
              let name = row.string("name"),
              let rootPath = row.string("root_path"),
              let kindRaw = row.string("kind"),
              let kind = ProjectKind(rawValue: kindRaw) else { return nil }
        return ProjectRecord(
            id: id,
            name: name,
            rootPath: rootPath,
            kind: kind,
            defaultBaseRef: row.string("default_base_ref"),
            worktreeBasePath: row.string("worktree_base_path"),
            hidden: row.bool("hidden"),
            createdAt: row.date("created_at") ?? Date(),
            updatedAt: row.date("updated_at") ?? Date()
        )
    }

    // MARK: - Worktrees

    public func upsertWorktree(_ worktree: WorktreeRecord) throws {
        let refsData = (try? encoder.encode(worktree.linkedRefs)) ?? Data("[]".utf8)
        let refsJSON = String(decoding: refsData, as: UTF8.self)
        try db.run("""
        INSERT INTO worktrees (
            id, project_id, name, display_name, path, branch, base_ref,
            parent_worktree_id, status, comment, unread, linked_refs_json,
            is_main, created_at, updated_at
        )
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            name = excluded.name,
            display_name = excluded.display_name,
            path = excluded.path,
            branch = excluded.branch,
            base_ref = excluded.base_ref,
            parent_worktree_id = excluded.parent_worktree_id,
            status = excluded.status,
            comment = excluded.comment,
            unread = excluded.unread,
            linked_refs_json = excluded.linked_refs_json,
            is_main = excluded.is_main,
            updated_at = excluded.updated_at;
        """, [
            .text(worktree.id),
            .text(worktree.projectId),
            .text(worktree.name),
            worktree.displayName.map(SQLValue.text) ?? .null,
            .text(worktree.path),
            worktree.branch.map(SQLValue.text) ?? .null,
            worktree.baseRef.map(SQLValue.text) ?? .null,
            worktree.parentWorktreeId.map(SQLValue.text) ?? .null,
            .text(worktree.status.rawValue),
            worktree.comment.map(SQLValue.text) ?? .null,
            .int(worktree.unread ? 1 : 0),
            .text(refsJSON),
            .int(worktree.isMain ? 1 : 0),
            .double(worktree.createdAt.timeIntervalSince1970),
            .double(worktree.updatedAt.timeIntervalSince1970),
        ])
    }

    public func listWorktrees(projectId: String? = nil) throws -> [WorktreeRecord] {
        let rows: [SQLRow]
        if let projectId {
            rows = try db.query("SELECT * FROM worktrees WHERE project_id = ? ORDER BY is_main DESC, updated_at DESC;", [.text(projectId)])
        } else {
            rows = try db.query("SELECT * FROM worktrees ORDER BY updated_at DESC;")
        }
        return rows.compactMap(decodeWorktree)
    }

    public func worktree(id: String) throws -> WorktreeRecord? {
        try db.query("SELECT * FROM worktrees WHERE id = ?;", [.text(id)]).first.flatMap(decodeWorktree)
    }

    public func worktree(path: String) throws -> WorktreeRecord? {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        return try db.query("SELECT * FROM worktrees WHERE path = ?;", [.text(normalized)]).first.flatMap(decodeWorktree)
    }

    public func deleteWorktree(id: String) throws {
        try db.run("DELETE FROM worktrees WHERE id = ?;", [.text(id)])
    }

    private func decodeWorktree(_ row: SQLRow) -> WorktreeRecord? {
        guard let projectId = row.string("project_id"),
              let name = row.string("name"),
              let path = row.string("path") else { return nil }
        let status = row.string("status").flatMap(WorkspaceStatus.init(rawValue:)) ?? .idle
        let refsJSON = row.string("linked_refs_json") ?? "[]"
        let refs = (try? decoder.decode([LinkedReference].self, from: Data(refsJSON.utf8))) ?? []
        var record = WorktreeRecord(
            projectId: projectId,
            name: name,
            displayName: row.string("display_name"),
            path: path,
            branch: row.string("branch"),
            baseRef: row.string("base_ref"),
            parentWorktreeId: row.string("parent_worktree_id"),
            status: status,
            comment: row.string("comment"),
            unread: row.bool("unread"),
            linkedRefs: refs,
            isMain: row.bool("is_main"),
            createdAt: row.date("created_at") ?? Date(),
            updatedAt: row.date("updated_at") ?? Date()
        )
        if let storedId = row.string("id") { record.id = storedId }
        return record
    }

    // MARK: - Conversations & FTS5 Search

    public func upsertConversation(_ conv: ConversationIndexRecord, messages: [IndexedMessage]) throws {
        try db.transaction {
            let resolvedWorktreeId = try resolveMatchingWorktreeId(explicit: conv.worktreeId, workDir: conv.workDir)
            try db.run("""
            INSERT INTO conversations (id, title, model, worktree_id, work_dir, message_count, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                title = excluded.title,
                model = excluded.model,
                worktree_id = COALESCE(excluded.worktree_id, conversations.worktree_id),
                work_dir = excluded.work_dir,
                message_count = excluded.message_count,
                updated_at = excluded.updated_at;
            """, [
                .text(conv.id.uuidString),
                .text(conv.title),
                .text(conv.model),
                resolvedWorktreeId.map(SQLValue.text) ?? .null,
                .text(conv.workDir),
                .int(Int64(conv.messageCount)),
                .double(conv.createdAt.timeIntervalSince1970),
                .double(conv.updatedAt.timeIntervalSince1970),
            ])

            try db.run("DELETE FROM messages WHERE conversation_id = ?;", [.text(conv.id.uuidString)])
            try db.run("DELETE FROM messages_fts WHERE conversation_id = ?;", [.text(conv.id.uuidString)])

            for m in messages {
                try db.run("""
                INSERT INTO messages (id, conversation_id, seq, role, text, reasoning, tool_name)
                VALUES (?, ?, ?, ?, ?, ?, ?);
                """, [
                    .text(m.id.uuidString),
                    .text(conv.id.uuidString),
                    .int(Int64(m.seq)),
                    .text(m.role),
                    .text(m.text),
                    .text(m.reasoning),
                    m.toolName.map(SQLValue.text) ?? .null,
                ])

                let body = m.reasoning.isEmpty ? m.text : "\(m.text)\n\(m.reasoning)"
                if !body.isEmpty || !conv.title.isEmpty {
                    try db.run("""
                    INSERT INTO messages_fts (conversation_id, message_id, title, body)
                    VALUES (?, ?, ?, ?);
                    """, [
                        .text(conv.id.uuidString),
                        .text(m.id.uuidString),
                        .text(conv.title),
                        .text(body),
                    ])
                }
            }
        }
    }

    public func deleteConversation(id: UUID) throws {
        try db.transaction {
            try db.run("DELETE FROM messages_fts WHERE conversation_id = ?;", [.text(id.uuidString)])
            try db.run("DELETE FROM conversations WHERE id = ?;", [.text(id.uuidString)])
        }
    }

    /// Searches messages across all indexed conversations using FTS5 trigram for >= 3-char queries,
    /// falling back to escaped LIKE for short 1-2 character queries (e.g. CJK terms like "修图" or "AI").
    public func searchMessages(query: String, worktreeId: String? = nil, limit: Int = 25) throws -> [SearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let clampedLimit = max(1, min(limit, 200))

        if trimmed.count >= 3 {
            let ftsQuery = "\"\(trimmed.replacingOccurrences(of: "\"", with: "\"\""))\""
            var sql = """
            SELECT c.id AS conversation_id, c.title AS title, c.worktree_id AS worktree_id,
                   c.work_dir AS work_dir, c.updated_at AS updated_at,
                   m.id AS message_id, m.role AS role, m.text AS text
            FROM messages_fts f
            JOIN messages m ON m.id = f.message_id
            JOIN conversations c ON c.id = f.conversation_id
            WHERE messages_fts MATCH ?
            """
            var params: [SQLValue] = [.text(ftsQuery)]
            if let worktreeId {
                sql += " AND c.worktree_id = ?"
                params.append(.text(worktreeId))
            }
            sql += " ORDER BY bm25(messages_fts), c.updated_at DESC LIMIT ?;"
            params.append(.int(Int64(clampedLimit)))

            let rows = try db.query(sql, params)
            if !rows.isEmpty {
                return rows.compactMap { decodeSearchHit($0, query: trimmed) }
            }
        }

        let escaped = trimmed
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        let pattern = "%\(escaped)%"
        var sql = """
        SELECT c.id AS conversation_id, c.title AS title, c.worktree_id AS worktree_id,
               c.work_dir AS work_dir, c.updated_at AS updated_at,
               m.id AS message_id, m.role AS role, m.text AS text
        FROM messages m
        JOIN conversations c ON c.id = m.conversation_id
        WHERE (m.text LIKE ? ESCAPE '\\' OR c.title LIKE ? ESCAPE '\\')
        """
        var params: [SQLValue] = [.text(pattern), .text(pattern)]
        if let worktreeId {
            sql += " AND c.worktree_id = ?"
            params.append(.text(worktreeId))
        }
        sql += " ORDER BY c.updated_at DESC, m.seq DESC LIMIT ?;"
        params.append(.int(Int64(clampedLimit)))
        return try db.query(sql, params).compactMap { decodeSearchHit($0, query: trimmed) }
    }

    private func decodeSearchHit(_ row: SQLRow, query: String) -> SearchHit? {
        guard let cidStr = row.string("conversation_id"),
              let cid = UUID(uuidString: cidStr),
              let midStr = row.string("message_id"),
              let mid = UUID(uuidString: midStr),
              let role = row.string("role"),
              let text = row.string("text") else { return nil }
        return SearchHit(
            conversationId: cid,
            conversationTitle: row.string("title") ?? "",
            worktreeId: row.string("worktree_id"),
            workDir: row.string("work_dir") ?? "",
            messageId: mid,
            role: role,
            snippet: Self.makeSnippet(text: text, query: query),
            updatedAt: row.date("updated_at") ?? Date()
        )
    }

    private static func makeSnippet(text: String, query: String) -> String {
        let singleLine = text.replacingOccurrences(of: "\n", with: " ")
        guard let range = singleLine.range(of: query, options: .caseInsensitive) else {
            return String(singleLine.prefix(140))
        }
        let start = singleLine.index(range.lowerBound, offsetBy: -40, limitedBy: singleLine.startIndex) ?? singleLine.startIndex
        let end = singleLine.index(range.upperBound, offsetBy: 80, limitedBy: singleLine.endIndex) ?? singleLine.endIndex
        let prefix = start > singleLine.startIndex ? "…" : ""
        let suffix = end < singleLine.endIndex ? "…" : ""
        return prefix + singleLine[start..<end] + suffix
    }

    private func resolveMatchingWorktreeId(explicit: String?, workDir: String) throws -> String? {
        if let explicit { return explicit }
        let normalized = URL(fileURLWithPath: workDir).standardizedFileURL.path
        let rows = try db.query(
            "SELECT id FROM worktrees WHERE ? = path OR ? LIKE path || '/%' ORDER BY length(path) DESC LIMIT 1;",
            [.text(normalized), .text(normalized)]
        )
        return rows.first?.string("id")
    }

    // MARK: - Memories

    public func listMemories(limit: Int = 200) throws -> [MemoryRecord] {
        try db.query("SELECT * FROM memories ORDER BY created_at DESC LIMIT ?;", [.int(Int64(limit))]).compactMap { row in
            guard let idStr = row.string("id"), let id = UUID(uuidString: idStr),
                  let text = row.string("text") else { return nil }
            return MemoryRecord(id: id, text: text, createdAt: row.date("created_at") ?? Date())
        }
    }

    @discardableResult
    public func addMemory(_ text: String, id: UUID = UUID(), createdAt: Date = Date()) throws -> MemoryRecord {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = try db.query("SELECT * FROM memories WHERE text = ?;", [.text(trimmed)]).first,
           let idStr = existing.string("id"), let existingID = UUID(uuidString: idStr) {
            return MemoryRecord(id: existingID, text: trimmed, createdAt: existing.date("created_at") ?? createdAt)
        }
        let record = MemoryRecord(id: id, text: trimmed, createdAt: createdAt)
        try db.run("""
        INSERT INTO memories (id, short_id, text, created_at)
        VALUES (?, ?, ?, ?);
        """, [
            .text(record.id.uuidString),
            .text(record.shortId),
            .text(record.text),
            .double(record.createdAt.timeIntervalSince1970),
        ])
        return record
    }

    @discardableResult
    public func removeMemory(identifier: String) throws -> Bool {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let changes = try db.run(
            "DELETE FROM memories WHERE lower(short_id) = ? OR lower(id) = ?;",
            [.text(trimmed), .text(trimmed)]
        )
        return changes > 0
    }

    // MARK: - Status & Legacy Import

    public func statusReport(layout: CorePathLayout = .default) throws -> CoreStatusReport {
        func count(_ table: String) throws -> Int {
            Int(try db.query("SELECT COUNT(*) AS n FROM \(table);").first?.int("n") ?? 0)
        }
        return CoreStatusReport(
            rootPath: layout.root.path,
            databasePath: db.path,
            projectCount: try count("projects"),
            worktreeCount: try count("worktrees"),
            conversationCount: try count("conversations"),
            messageCount: try count("messages"),
            memoryCount: try count("memories")
        )
    }

    /// Non-destructively indexes existing `~/Toolula/Chats/*.json` and `~/Toolula/Data/memory.json`
    /// into SQLite without modifying legacy JSON files.
    @discardableResult
    public func importLegacyFiles(layout: CorePathLayout = .default) throws -> CoreStatusReport {
        let fm = FileManager.default
        if let chatFiles = try? fm.contentsOfDirectory(at: layout.chats, includingPropertiesForKeys: nil) {
            for file in chatFiles where file.pathExtension == "json" && file.lastPathComponent != "index.json" {
                guard let data = try? Data(contentsOf: file),
                      let legacy = try? decoder.decode(LegacyConversationJSON.self, from: data) else { continue }
                let idx = ConversationIndexRecord(
                    id: legacy.id,
                    title: legacy.title ?? "",
                    model: legacy.model ?? "",
                    worktreeId: nil,
                    workDir: legacy.workDir ?? NSHomeDirectory(),
                    messageCount: legacy.messages.count,
                    createdAt: legacy.created ?? Date(),
                    updatedAt: legacy.updated ?? Date()
                )
                let msgs = legacy.messages.enumerated().map { seq, m in
                    IndexedMessage(
                        id: m.id ?? UUID(),
                        conversationId: legacy.id,
                        seq: seq,
                        role: m.role,
                        text: m.text ?? "",
                        reasoning: m.reasoning ?? "",
                        toolName: m.toolName
                    )
                }
                try upsertConversation(idx, messages: msgs)
            }
        }

        let memoryFile = layout.data.appendingPathComponent("memory.json")
        if let data = try? Data(contentsOf: memoryFile),
           let items = try? decoder.decode([LegacyMemoryJSON].self, from: data) {
            for item in items {
                _ = try? addMemory(item.text, id: item.id, createdAt: item.created ?? Date())
            }
        }

        return try statusReport(layout: layout)
    }

    // MARK: - Workspace Layouts & Browser State

    public func saveLayout(_ node: WorkspacePaneNode, forWorktreeId worktreeId: String) throws {
        let data = try encoder.encode(node)
        let json = String(decoding: data, as: UTF8.self)
        try db.run("""
        INSERT INTO workspace_layouts (worktree_id, layout_json, updated_at)
        VALUES (?, ?, ?)
        ON CONFLICT(worktree_id) DO UPDATE SET
            layout_json = excluded.layout_json,
            updated_at = excluded.updated_at;
        """, [.text(worktreeId), .text(json), .double(Date().timeIntervalSince1970)])
    }

    public func loadLayout(forWorktreeId worktreeId: String) throws -> WorkspacePaneNode? {
        guard let json = try db.query("SELECT layout_json FROM workspace_layouts WHERE worktree_id = ?;", [.text(worktreeId)]).first?.string("layout_json") else {
            return nil
        }
        return try? decoder.decode(WorkspacePaneNode.self, from: Data(json.utf8))
    }

    public func listBrowserProfiles() throws -> [BrowserProfile] {
        try db.query("SELECT * FROM browser_profiles ORDER BY created_at ASC;").compactMap { row in
            guard let id = row.string("id"), let name = row.string("name") else { return nil }
            return BrowserProfile(id: id, name: name, createdAt: row.date("created_at") ?? Date())
        }
    }

    public func upsertBrowserProfile(_ profile: BrowserProfile) throws {
        try db.run("""
        INSERT INTO browser_profiles (id, name, created_at)
        VALUES (?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET name = excluded.name;
        """, [.text(profile.id), .text(profile.name), .double(profile.createdAt.timeIntervalSince1970)])
    }

    public func addBrowserAnnotation(_ annotation: BrowserAnnotation) throws {
        try db.run("""
        INSERT INTO browser_annotations (id, page_id, url, note, selector, sent, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?);
        """, [
            .text(annotation.id.uuidString),
            .text(annotation.pageId),
            .text(annotation.url),
            .text(annotation.note),
            annotation.selector.map(SQLValue.text) ?? .null,
            .int(annotation.sent ? 1 : 0),
            .double(annotation.createdAt.timeIntervalSince1970)
        ])
    }

    public func listBrowserAnnotations(pageId: String? = nil, unsentOnly: Bool = false) throws -> [BrowserAnnotation] {
        var sql = "SELECT * FROM browser_annotations WHERE 1=1"
        var params: [SQLValue] = []
        if let pageId {
            sql += " AND page_id = ?"
            params.append(.text(pageId))
        }
        if unsentOnly {
            sql += " AND sent = 0"
        }
        sql += " ORDER BY created_at ASC;"
        return try db.query(sql, params).compactMap { row in
            guard let idStr = row.string("id"), let id = UUID(uuidString: idStr),
                  let pid = row.string("page_id"), let url = row.string("url"),
                  let note = row.string("note") else { return nil }
            return BrowserAnnotation(
                id: id,
                pageId: pid,
                url: url,
                note: note,
                selector: row.string("selector"),
                sent: row.bool("sent"),
                createdAt: row.date("created_at") ?? Date()
            )
        }
    }

    public func markAnnotationsSent(pageId: String) throws {
        try db.run("UPDATE browser_annotations SET sent = 1 WHERE page_id = ?;", [.text(pageId)])
    }

    // MARK: - Phase 3: Fleet Orchestration & Mailbox

    public func upsertFleetRun(_ run: FleetRunRecord) throws {
        try db.run("""
        INSERT INTO fleet_runs (id, title, prompt, project_id, parent_worktree_id, strategy, status, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            title = excluded.title,
            prompt = excluded.prompt,
            status = excluded.status,
            updated_at = excluded.updated_at;
        """, [
            .text(run.id),
            .text(run.title),
            .text(run.prompt),
            .text(run.projectId),
            .text(run.parentWorktreeId),
            .text(run.strategy.rawValue),
            .text(run.status.rawValue),
            .double(run.createdAt.timeIntervalSince1970),
            .double(run.updatedAt.timeIntervalSince1970)
        ])
    }

    public func listFleetRuns(limit: Int = 40) throws -> [FleetRunRecord] {
        try db.query(
            "SELECT * FROM fleet_runs ORDER BY updated_at DESC LIMIT ?;",
            [.int(Int64(max(1, limit)))]
        ).compactMap { row -> FleetRunRecord? in
            guard let id = row.string("id"),
                  let title = row.string("title"),
                  let prompt = row.string("prompt"),
                  let projectId = row.string("project_id"),
                  let parentWorktreeId = row.string("parent_worktree_id"),
                  let stratRaw = row.string("strategy"),
                  let strategy = FleetStrategy(rawValue: stratRaw),
                  let stRaw = row.string("status"),
                  let status = FleetRunStatus(rawValue: stRaw) else { return nil }
            return FleetRunRecord(
                id: id,
                title: title,
                prompt: prompt,
                projectId: projectId,
                parentWorktreeId: parentWorktreeId,
                strategy: strategy,
                status: status,
                createdAt: row.date("created_at") ?? Date(),
                updatedAt: row.date("updated_at") ?? Date()
            )
        }
    }

    public func upsertFleetWorker(_ worker: FleetWorkerRecord) throws {
        if worker.status == .merged, worker.nativeSessionID != nil {
            try db.run("UPDATE worktrees SET status='done', unread=0 WHERE id=?", [.text(worker.worktreeId)])
        }
        try db.run("""
        INSERT INTO fleet_workers (
            id, run_id, name, role, runner, model_id, worktree_id, branch,
            terminal_handle, conversation_id, status, summary,
            changed_file_count, additions, deletions, created_at, updated_at
        )
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            branch = excluded.branch,
            terminal_handle = excluded.terminal_handle,
            conversation_id = excluded.conversation_id,
            status = excluded.status,
            summary = excluded.summary,
            changed_file_count = excluded.changed_file_count,
            additions = excluded.additions,
            deletions = excluded.deletions,
            updated_at = excluded.updated_at;
        """, [
            .text(worker.id),
            .text(worker.runId),
            .text(worker.name),
            .text(worker.role),
            .text(worker.runner.rawValue),
            .text(worker.modelId),
            .text(worker.worktreeId),
            worker.branch.map(SQLValue.text) ?? .null,
            worker.terminalHandle.map(SQLValue.text) ?? .null,
            worker.conversationId.map { .text($0.uuidString) } ?? .null,
            .text(worker.status.rawValue),
            .text(worker.summary),
            .int(Int64(worker.changedFileCount)),
            .int(Int64(worker.additions)),
            .int(Int64(worker.deletions)),
            .double(worker.createdAt.timeIntervalSince1970),
            .double(worker.updatedAt.timeIntervalSince1970)
        ])
    }

    public func listFleetWorkers(runId: String? = nil) throws -> [FleetWorkerRecord] {
        let sql = runId != nil
            ? "SELECT * FROM fleet_workers WHERE run_id = ? ORDER BY created_at ASC;"
            : "SELECT * FROM fleet_workers ORDER BY created_at DESC;"
        let params: [SQLValue] = runId.map { [.text($0)] } ?? []
        return try db.query(sql, params).compactMap { row -> FleetWorkerRecord? in
            guard let id = row.string("id"),
                  let rId = row.string("run_id"),
                  let name = row.string("name"),
                  let role = row.string("role"),
                  let runnerRaw = row.string("runner"),
                  let runner = AgentRunnerKind(rawValue: runnerRaw),
                  let wtId = row.string("worktree_id"),
                  let statusRaw = row.string("status"),
                  let status = FleetWorkerStatus(rawValue: statusRaw) else { return nil }
            return FleetWorkerRecord(
                id: id,
                runId: rId,
                name: name,
                role: role,
                runner: runner,
                modelId: row.string("model_id") ?? "",
                worktreeId: wtId,
                branch: row.string("branch"),
                terminalHandle: row.string("terminal_handle"),
                conversationId: row.string("conversation_id").flatMap(UUID.init(uuidString:)),
                status: status,
                summary: row.string("summary") ?? "",
                changedFileCount: Int(row.int("changed_file_count") ?? 0),
                additions: Int(row.int("additions") ?? 0),
                deletions: Int(row.int("deletions") ?? 0),
                createdAt: row.date("created_at") ?? Date(),
                updatedAt: row.date("updated_at") ?? Date()
            )
        }
    }

    public func addMailboxMessage(_ message: MailboxMessage) throws {
        try db.run("""
        INSERT INTO agent_mailbox (
            id, run_id, worker_id, worktree_id, from_name, to_name, kind,
            title, body, resolved, resolution, created_at
        )
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            resolved = excluded.resolved,
            resolution = excluded.resolution,
            body = excluded.body;
        """, [
            .text(message.id),
            .text(message.runId),
            message.workerId.map(SQLValue.text) ?? .null,
            message.worktreeId.map(SQLValue.text) ?? .null,
            .text(message.fromName),
            .text(message.toName),
            .text(message.kind.rawValue),
            .text(message.title),
            .text(message.body),
            .int(message.resolved ? 1 : 0),
            message.resolution.map(SQLValue.text) ?? .null,
            .double(message.createdAt.timeIntervalSince1970)
        ])
    }

    public func listMailboxMessages(runId: String? = nil, unresolvedOnly: Bool = false) throws -> [MailboxMessage] {
        var sql = "SELECT * FROM agent_mailbox WHERE 1=1"
        var params: [SQLValue] = []
        if let runId {
            sql += " AND run_id = ?"
            params.append(.text(runId))
        }
        if unresolvedOnly {
            sql += " AND resolved = 0"
        }
        sql += " ORDER BY created_at DESC;"
        return try db.query(sql, params).compactMap { row -> MailboxMessage? in
            guard let id = row.string("id"),
                  let rId = row.string("run_id"),
                  let fromName = row.string("from_name"),
                  let toName = row.string("to_name"),
                  let kindRaw = row.string("kind"),
                  let kind = MailboxKind(rawValue: kindRaw),
                  let title = row.string("title"),
                  let body = row.string("body") else { return nil }
            return MailboxMessage(
                id: id,
                runId: rId,
                workerId: row.string("worker_id"),
                worktreeId: row.string("worktree_id"),
                fromName: fromName,
                toName: toName,
                kind: kind,
                title: title,
                body: body,
                resolved: row.bool("resolved"),
                resolution: row.string("resolution"),
                createdAt: row.date("created_at") ?? Date()
            )
        }
    }

    public func resolveMailboxMessage(id: String, resolution: String) throws {
        try db.run(
            "UPDATE agent_mailbox SET resolved = 1, resolution = ? WHERE id = ?;",
            [.text(resolution), .text(id)]
        )
    }

    func resolvePendingMailboxMessage(id: String, resolution: String) throws -> Bool {
        try db.run(
            "UPDATE agent_mailbox SET resolved = 1, resolution = ? WHERE id = ? AND resolved = 0;",
            [.text(resolution), .text(id)]
        ) == 1
    }

    // MARK: - Bots & Scheduled / Heartbeat Runs (Phase 4)

    /// Seed the journal on creation. Later configuration saves may come from a stale UI or another process.
    /// Only appendBotJournal and binding changes should update a running Bot's journal.
    public func upsertBot(_ bot: BotRecord) throws {
        let connectorsJSON = (try? String(data: encoder.encode(bot.connectors), encoding: .utf8)) ?? "[]"
        try db.run("""
        INSERT INTO bots (
            id, name, role, preamble, project_id, worktree_id, runner, model_id,
            schedule_kind, interval_minutes, cron_expression, workspace_mode,
            heartbeat_seconds, auto_approve, enabled, memory_journal, connectors_json,
            last_run_at, next_run_at, last_heartbeat_at, created_at, updated_at
        )
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            name = excluded.name,
            role = excluded.role,
            preamble = excluded.preamble,
            project_id = excluded.project_id,
            worktree_id = excluded.worktree_id,
            runner = excluded.runner,
            model_id = excluded.model_id,
            schedule_kind = excluded.schedule_kind,
            interval_minutes = excluded.interval_minutes,
            cron_expression = excluded.cron_expression,
            workspace_mode = excluded.workspace_mode,
            heartbeat_seconds = excluded.heartbeat_seconds,
            auto_approve = excluded.auto_approve,
            enabled = excluded.enabled,
            connectors_json = excluded.connectors_json,
            last_run_at = excluded.last_run_at,
            next_run_at = excluded.next_run_at,
            last_heartbeat_at = excluded.last_heartbeat_at,
            updated_at = excluded.updated_at;
        """, [
            .text(bot.id),
            .text(bot.name),
            .text(bot.role),
            .text(bot.preamble),
            bot.projectId.map(SQLValue.text) ?? .null,
            bot.worktreeId.map(SQLValue.text) ?? .null,
            .text(bot.runner.rawValue),
            .text(bot.modelId),
            .text(bot.scheduleKind.rawValue),
            .int(Int64(bot.intervalMinutes)),
            .text(bot.cronExpression),
            .text(bot.workspaceMode.rawValue),
            .int(Int64(bot.heartbeatSeconds)),
            .int(bot.autoApprove ? 1 : 0),
            .int(bot.enabled ? 1 : 0),
            .text(bot.memoryJournal),
            .text(connectorsJSON),
            bot.lastRunAt.map { .double($0.timeIntervalSince1970) } ?? .null,
            bot.nextRunAt.map { .double($0.timeIntervalSince1970) } ?? .null,
            bot.lastHeartbeatAt.map { .double($0.timeIntervalSince1970) } ?? .null,
            .double(bot.createdAt.timeIntervalSince1970),
            .double(bot.updatedAt.timeIntervalSince1970)
        ])
        try db.run("UPDATE bots SET species=?, office=?, edits_files=? WHERE id=?", [bot.species.map { .text($0.rawValue) } ?? .null, .int(bot.office == true ? 1 : 0), .int(bot.editsFiles == true ? 1 : 0), .text(bot.id)])
    }

    public func listBots(projectId: String? = nil) throws -> [BotRecord] {
        let sql = projectId != nil
            ? "SELECT * FROM bots WHERE project_id = ? ORDER BY updated_at DESC;"
            : "SELECT * FROM bots ORDER BY updated_at DESC;"
        let params: [SQLValue] = projectId.map { [.text($0)] } ?? []
        return try db.query(sql, params).compactMap(decodeBotRow)
    }

    public func getBot(selector: String) throws -> BotRecord? {
        let trimmed = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        if let row = try db.query("SELECT * FROM bots WHERE id = ? LIMIT 1;", [.text(trimmed)]).first,
           let bot = decodeBotRow(row) {
            return bot
        }
        return try listBots().first { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    public func deleteBot(id: String) throws {
        try db.transaction {
            guard try db.query("""
                SELECT 1 FROM bot_delegations d JOIN bot_runs c ON c.id=d.child
                LEFT JOIN bot_runs p ON p.id=d.parent
                WHERE c.finished_at IS NULL AND (p.bot_id=? OR c.bot_id=?) LIMIT 1
                """, [.text(id), .text(id)]).isEmpty else {
                throw BotRuntime.Failure("Finish or decline outstanding delegations before deleting this Bot.")
            }
            try db.run("DELETE FROM bots WHERE id = ?;", [.text(id)])
        }
    }

    /// Only one UI may start a queued run, even if several windows show the same row.
    public func claimQueuedBotRun(_ run: BotRunRecord) throws -> Bool {
        try db.run("""
            UPDATE bot_runs SET status = 'running'
            WHERE id = ? AND bot_id = ? AND status = 'queued'
              AND NOT EXISTS (SELECT 1 FROM bot_delegations WHERE child = bot_runs.id)
              AND NOT EXISTS (SELECT 1 FROM runtime_jobs WHERE run_id = bot_runs.id)
              AND EXISTS (SELECT 1 FROM bots WHERE id = bot_runs.bot_id AND enabled = 1);
            """, [.text(run.id), .text(run.botId)]) == 1
    }

    public func upsertBotRun(_ run: BotRunRecord) throws {
        try db.run("""
        INSERT INTO bot_runs (
            id, bot_id, trigger_reason, worktree_id, branch, terminal_handle,
            conversation_id, status, summary, changed_file_count, additions, deletions,
            started_at, finished_at
        )
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            worktree_id = excluded.worktree_id,
            branch = excluded.branch,
            terminal_handle = excluded.terminal_handle,
            conversation_id = excluded.conversation_id,
            status = excluded.status,
            summary = excluded.summary,
            changed_file_count = excluded.changed_file_count,
            additions = excluded.additions,
            deletions = excluded.deletions,
            finished_at = excluded.finished_at;
        """, [
            .text(run.id),
            .text(run.botId),
            .text(run.triggerReason),
            run.worktreeId.map(SQLValue.text) ?? .null,
            run.branch.map(SQLValue.text) ?? .null,
            run.terminalHandle.map(SQLValue.text) ?? .null,
            run.conversationId.map { .text($0.uuidString) } ?? .null,
            .text(run.status.rawValue),
            .text(run.summary),
            .int(Int64(run.changedFileCount)),
            .int(Int64(run.additions)),
            .int(Int64(run.deletions)),
            .double(run.startedAt.timeIntervalSince1970),
            run.finishedAt.map { .double($0.timeIntervalSince1970) } ?? .null
        ])
    }

    public func listBotRuns(botId: String? = nil, limit: Int = 50) throws -> [BotRunRecord] {
        let sql = botId != nil
            ? "SELECT * FROM bot_runs WHERE bot_id = ? ORDER BY started_at DESC LIMIT ?;"
            : "SELECT * FROM bot_runs ORDER BY started_at DESC LIMIT ?;"
        let params: [SQLValue] = botId != nil ? [.text(botId!), .int(Int64(limit))] : [.int(Int64(limit))]
        return try db.query(sql, params).compactMap(decodeRun)
    }

    public func activeAndRecentRuns() throws -> [BotRunRecord] {
        try db.query("""
            SELECT * FROM bot_runs WHERE finished_at IS NULL OR id IN
            (SELECT id FROM bot_runs ORDER BY started_at DESC LIMIT 100)
            ORDER BY started_at DESC
            """).compactMap(decodeRun)
    }

    public func botRun(id: String) throws -> BotRunRecord? {
        try db.query("SELECT * FROM bot_runs WHERE id = ?", [.text(id)]).first.flatMap(decodeRun)
    }

    func decodeRun(_ row: SQLRow) -> BotRunRecord? {
        guard let id = row.string("id"),
              let bId = row.string("bot_id"),
              let statusRaw = row.string("status"),
              let status = BotRunStatus(rawValue: statusRaw) else { return nil }
        return BotRunRecord(
            id: id,
            botId: bId,
            triggerReason: row.string("trigger_reason") ?? "manual",
            worktreeId: row.string("worktree_id"),
            branch: row.string("branch"),
            terminalHandle: row.string("terminal_handle"),
            conversationId: row.string("conversation_id").flatMap(UUID.init(uuidString:)),
            status: status,
            summary: row.string("summary") ?? "",
            changedFileCount: Int(row.int("changed_file_count") ?? 0),
            additions: Int(row.int("additions") ?? 0),
            deletions: Int(row.int("deletions") ?? 0),
            startedAt: row.date("started_at") ?? Date(),
            finishedAt: row.date("finished_at")
        )
    }

    private func decodeBotRow(_ row: SQLRow) -> BotRecord? {
        guard let id = row.string("id"),
              let name = row.string("name"),
              let role = row.string("role"),
              let preamble = row.string("preamble") else { return nil }
        let runner = AgentRunnerKind(rawValue: row.string("runner") ?? "") ?? .pelorusLocal
        let schedule = BotScheduleKind(rawValue: row.string("schedule_kind") ?? "") ?? .manual
        let wsMode = BotWorkspaceMode(rawValue: row.string("workspace_mode") ?? "") ?? .isolatedChildWorktree
        let connectors: [BotConnectorBinding]
        if let json = row.string("connectors_json"), let data = json.data(using: .utf8),
           let decoded = try? decoder.decode([BotConnectorBinding].self, from: data) {
            connectors = decoded
        } else {
            connectors = []
        }
        var bot = BotRecord(
            id: id,
            name: name,
            role: role,
            preamble: preamble,
            projectId: row.string("project_id"),
            worktreeId: row.string("worktree_id"),
            runner: runner,
            modelId: row.string("model_id") ?? "",
            scheduleKind: schedule,
            intervalMinutes: Int(row.int("interval_minutes") ?? 60),
            cronExpression: row.string("cron_expression") ?? "0 9 * * 1-5",
            workspaceMode: wsMode,
            heartbeatSeconds: Int(row.int("heartbeat_seconds") ?? 300),
            autoApprove: row.bool("auto_approve"),
            enabled: row.bool("enabled"),
            memoryJournal: row.string("memory_journal") ?? "",
            connectors: connectors,
            species: row.string("species").flatMap(PodSpecies.init(rawValue:)),
            lastRunAt: row.date("last_run_at"),
            nextRunAt: row.date("next_run_at"),
            lastHeartbeatAt: row.date("last_heartbeat_at"),
            createdAt: row.date("created_at") ?? Date(),
            updatedAt: row.date("updated_at") ?? Date()
        )
        if row.bool("office") { bot.office = true }
        if row.bool("edits_files") { bot.editsFiles = true }
        return bot
    }

    // MARK: - Connector Events (Schema v5)

    public func recordConnectorEvent(_ event: ConnectorEventRecord) throws {
        let matchedJSON = (try? String(data: encoder.encode(event.matchedBotIds), encoding: .utf8)) ?? "[]"
        try db.run("""
        INSERT INTO connector_events (id, kind, target, event_name, summary, matched_bot_ids_json, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            summary = excluded.summary,
            matched_bot_ids_json = excluded.matched_bot_ids_json;
        """, [
            .text(event.id),
            .text(event.kind.rawValue),
            .text(event.target),
            .text(event.eventName),
            .text(event.summary),
            .text(matchedJSON),
            .double(event.createdAt.timeIntervalSince1970)
        ])
    }

    public func listConnectorEvents(limit: Int = 50) throws -> [ConnectorEventRecord] {
        let rows = try db.query(
            "SELECT * FROM connector_events ORDER BY created_at DESC LIMIT ?;",
            [.int(Int64(max(1, limit)))]
        )
        return rows.compactMap { row in
            guard let id = row.string("id"),
                  let kindRaw = row.string("kind"),
                  let kind = BotConnectorKind(rawValue: kindRaw) else { return nil }
            let matched: [String]
            if let json = row.string("matched_bot_ids_json"),
               let data = json.data(using: .utf8),
               let decoded = try? decoder.decode([String].self, from: data) {
                matched = decoded
            } else {
                matched = []
            }
            return ConnectorEventRecord(
                id: id,
                kind: kind,
                target: row.string("target") ?? "",
                eventName: row.string("event_name") ?? "",
                summary: row.string("summary") ?? "",
                matchedBotIds: matched,
                createdAt: row.date("created_at") ?? Date()
            )
        }
    }
}

private struct LegacyConversationJSON: Decodable {
    var id: UUID
    var title: String?
    var model: String?
    var workDir: String?
    var created: Date?
    var updated: Date?
    var messages: [LegacyMessageJSON]
}

private struct LegacyMessageJSON: Decodable {
    var id: UUID?
    var role: String
    var text: String?
    var reasoning: String?
    var toolName: String?
}

private struct LegacyMemoryJSON: Decodable {
    var id: UUID
    var text: String
    var created: Date?
}
