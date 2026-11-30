import GRDB

/// The Mac work protocol's local mirror: tasks, steps, approvals, presence and leases, as read from and written to the `rick-work` zone.
/// These tables have no triggers; the writers queue their own records.
public enum WorkSchema {
    public static func install(in db: Database) throws {
        for sql in statements { try db.execute(sql: sql) }
    }

    /// A rowid table on purpose: SQLite's update hook, which every GRDB observation rides on, is silent for WITHOUT ROWID tables, so the phone's Mac list never saw a Mac's presence arrive.
    static let presence = """
        CREATE TABLE presence (
            device TEXT PRIMARY KEY, name TEXT NOT NULL, platform TEXT NOT NULL, state TEXT NOT NULL, plugged INTEGER, holding INTEGER,
            low_power INTEGER, lid_helper INTEGER, stay_reachable INTEGER, lid_awake INTEGER, lid_wanted INTEGER, hold_release TEXT, curtain TEXT, active_task TEXT, heartbeat_at DATETIME NOT NULL, app_version TEXT)
        """

    /// Moves a presence table made WITHOUT ROWID onto a rowid table, rows kept.
    static func rebuildPresence(in db: Database) throws {
        guard let sql = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'presence'"), sql.uppercased().contains("WITHOUT ROWID") else { return }
        try db.execute(sql: "ALTER TABLE presence RENAME TO presence_old")
        try db.execute(sql: presence)
        try db.execute(sql: "INSERT INTO presence SELECT * FROM presence_old")
        try db.execute(sql: "DROP TABLE presence_old")
    }

    private static let statements = [
        """
        CREATE TABLE mac_task (
            id TEXT PRIMARY KEY, origin TEXT NOT NULL, conversation TEXT, goal TEXT NOT NULL, done_when TEXT, title TEXT,
            state TEXT NOT NULL, claimed_by TEXT, engine_task TEXT, progress TEXT NOT NULL DEFAULT '', report TEXT, outcome TEXT,
            step_count INTEGER NOT NULL DEFAULT 0, cancel_requested INTEGER NOT NULL DEFAULT 0,
            created_at DATETIME NOT NULL, updated_at DATETIME NOT NULL)
        """,
        "CREATE INDEX mac_task_open ON mac_task (updated_at DESC) WHERE state NOT IN ('done', 'failed', 'cancelled')",
        "CREATE INDEX mac_task_conversation ON mac_task (conversation, created_at DESC) WHERE conversation IS NOT NULL",
        """
        CREATE TABLE mac_step (
            task_id TEXT NOT NULL REFERENCES mac_task(id) ON DELETE CASCADE, n INTEGER NOT NULL, kind TEXT NOT NULL,
            title TEXT NOT NULL, detail TEXT, status TEXT NOT NULL, ms INTEGER, at DATETIME NOT NULL, PRIMARY KEY (task_id, n)) WITHOUT ROWID
        """,
        """
        CREATE TABLE approval_prompt (
            id TEXT PRIMARY KEY, task_id TEXT, tool TEXT NOT NULL, action TEXT NOT NULL, summary TEXT NOT NULL, truncated INTEGER NOT NULL,
            risk TEXT NOT NULL, shown_risk TEXT, device TEXT NOT NULL, device_name TEXT NOT NULL, expires_at DATETIME NOT NULL, created_at DATETIME NOT NULL,
            state TEXT NOT NULL, decided_by TEXT, decided_at DATETIME, decision TEXT, hold_ms INTEGER)
        """,
        "CREATE INDEX approval_open ON approval_prompt (expires_at) WHERE state = 'pending'",
        presence,
        "CREATE TABLE lease (segment TEXT PRIMARY KEY, holder TEXT NOT NULL, token TEXT NOT NULL, expires_at DATETIME NOT NULL) WITHOUT ROWID",
    ]
}
