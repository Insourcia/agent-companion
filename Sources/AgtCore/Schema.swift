import Foundation
import GRDB

/// Database schema (spec §3). Each migration is versioned; the schema version is the number
/// of known migrations. Never modify a published migration: add a new one.
public enum AgtSchema {
    public static let migrationIDs = ["v1-socle", "v2-ingestion", "v3-interface", "v4-moteur", "v5-bus", "v6-destinations", "v7-cache", "v8-comptes", "v9-comptes-vus", "v10-conso", "v11-salles", "v12-budget-salles", "v13-questions", "v14-reponses-bus", "v15-agregats", "v16-performance", "v17-pression", "v18-equipe", "v19-salles-collegues", "v20-attente", "v21-effort", "v22-sous-agents", "v23-taches", "v24-hooks", "v25-remise-bus", "v26-premier-message", "v27-english-values", "v28-bus-route", "v29-bus-thread-handed", "v30-leftover-kills", "v31-sleep-history", "v32-session-stalls", "v33-bus-awaiting", "v35-quota-projections", "v36-owed-reply", "v37-session-ended", "v38-session-archived", "v39-open-points-numbers", "v40-open-points-prefix"]
    public static var version: Int { migrationIDs.count }

    /// Live state tables, emptied when the daemon starts (recomputed, never taken as ground truth).
    public static let liveTables = ["live_processes", "session_stalls"]

    public static var migrator: DatabaseMigrator { migrator(upTo: migrationIDs.count) }

    /// Migrator limited to the first `n` migrations (version upgrade tests).
    public static func migrator(upTo n: Int) -> DatabaseMigrator {
        var m = DatabaseMigrator()
        let all: [(String, String)] = [("v1-socle", v1)] + extraMigrations
        for (id, sql) in all.prefix(n) {
            m.registerMigration(id) { db in try db.execute(sql: sql) }
        }
        return m
    }

    /// Subsequent migrations, in order; their identifiers must appear in `migrationIDs`.
    static let extraMigrations: [(String, String)] = [("v2-ingestion", v2), ("v3-interface", v3), ("v4-moteur", v4), ("v5-bus", v5), ("v6-destinations", v6), ("v7-cache", v7), ("v8-comptes", v8), ("v9-comptes-vus", v9), ("v10-conso", v10), ("v11-salles", v11), ("v12-budget-salles", v12), ("v13-questions", v13), ("v14-reponses-bus", v14), ("v15-agregats", v15), ("v16-performance", v16), ("v17-pression", v17), ("v18-equipe", v18), ("v19-salles-collegues", v19), ("v20-attente", v20), ("v21-effort", v21), ("v22-sous-agents", v22), ("v23-taches", v23), ("v24-hooks", v24), ("v25-remise-bus", v25), ("v26-premier-message", v26), ("v27-english-values", v27), ("v28-bus-route", v28), ("v29-bus-thread-handed", v29), ("v30-leftover-kills", v30), ("v31-sleep-history", v31), ("v32-session-stalls", v32), ("v33-bus-awaiting", v33), ("v35-quota-projections", v35), ("v36-owed-reply", v36), ("v37-session-ended", v37), ("v38-session-archived", v38), ("v39-open-points-numbers", v39), ("v40-open-points-prefix", v40)]

    /// Covering index for a session's aggregates (`Ingester.updateAggregates`): without it, each end of file
    /// reread all of the session's rows, text included (38,000 messages, about twenty seconds cold,
    /// with the writer held the whole time). ~20 MB for 264,000 messages.
    static let v15 = """
    CREATE INDEX messages_aggregates ON messages(session_id, subagent_id, type, is_meta, model, ts, tokens_in, tokens_out);
    """

    /// Performance view: one sample per minute of each live session and of the Mac, kept 7 days
    /// (`PerfSampler`). CPU as a share of one core over the minute (100 = one full core).
    static let v16 = """
    CREATE TABLE perf_samples(
      at INTEGER NOT NULL, session_id TEXT NOT NULL, profile_id INTEGER,
      rss_bytes INTEGER, children_rss_bytes INTEGER, cpu_pct REAL, children_cpu_pct REAL, children INTEGER
    );
    CREATE INDEX perf_samples_at ON perf_samples(at, session_id);
    CREATE TABLE perf_system(
      at INTEGER PRIMARY KEY, load1 REAL, mem_used INTEGER, mem_total INTEGER, swap_used INTEGER, cpu_count INTEGER
    );
    """

    /// macOS memory pressure at each Mac sample (gap 93): free memory in % (`kern.memorystatus_level`)
    /// and alert level (1, 2, 4). Adaptive hibernation uses it, the Performance view plots it.
    static let v17 = """
    ALTER TABLE perf_system ADD COLUMN free_pct INTEGER;
    ALTER TABLE perf_system ADD COLUMN pressure_level INTEGER;
    """

    /// Team, "observe" step: matches with colleagues'
    /// sessions (one row per pair, first and last time seen: no hourly history), and cards published
    /// by this Mac in the bucket, to republish only on change and remove those that should no longer be there.
    /// v19: rooms between colleagues (`RoomRemote`). `room_invites`: invitations sent by this Mac (host);
    /// `room_guests`: invitations received (guest), with the chosen session, the cap and what has been spent.
    /// `ask_forks.scope`: a copy served to a colleague's room is never reused for another question
    /// (nor the reverse): the room does not see the private questions asked to the session.
    static let v19 = """
    CREATE TABLE room_invites(
      id TEXT PRIMARY KEY, room_id TEXT NOT NULL, bus TEXT NOT NULL, handle TEXT NOT NULL,
      status TEXT NOT NULL, session_title TEXT, created_at INTEGER NOT NULL, answered_at INTEGER,
      UNIQUE(room_id, handle)
    );
    CREATE TABLE room_guests(
      id TEXT PRIMARY KEY, bus TEXT NOT NULL, owner TEXT NOT NULL, subject TEXT NOT NULL,
      session_id TEXT, status TEXT NOT NULL, max_usd REAL, spent_usd REAL NOT NULL DEFAULT 0,
      questions INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL, answered_at INTEGER, last_question_at INTEGER
    );
    ALTER TABLE ask_forks ADD COLUMN scope TEXT;
    """

    /// Effort advice taken from Agent Burn Custom (6c85e2e): Claude Code records on each response the turn's effort
    /// (`perTurnEffort`, otherwise `effort`: low, medium, high, xhigh, max) and the thinking share of the output
    /// (`usage.output_tokens_details.thinking_tokens`). NULL: response indexed before this version, or written by
    /// a Claude Code version that did not record them. The v10 covering index includes them, so that usage
    /// reads are still served by the index alone.
    static let v21 = """
    ALTER TABLE messages ADD COLUMN effort TEXT;
    ALTER TABLE messages ADD COLUMN thinking_tokens INTEGER;
    DROP INDEX IF EXISTS messages_usage_cover;
    CREATE INDEX messages_usage_cover ON messages(ts, copy_id, session_id, model, tokens_in, tokens_out, cache_write, cache_write_1h, cache_read, effort, thinking_tokens)
      WHERE tokens_in IS NOT NULL;
    """

    /// Mutations of the native task list (`TaskCreate`, `TaskUpdate`, `TodoWrite`), one or more per message,
    /// replayed in message order by `TaskList`: they follow the message (reindexing, resume).
    static let v23 = """
    CREATE TABLE task_ops(
      message_uuid TEXT NOT NULL, seq INTEGER NOT NULL,
      kind TEXT NOT NULL CHECK(kind IN ('create','update','todos','todo')),
      task_id TEXT, subject TEXT, status TEXT, active_form TEXT,
      PRIMARY KEY(message_uuid, seq)
    ) WITHOUT ROWID;
    """

    /// Link from a subagent to the tool call (`Task`, `Agent`) that launched it, and its description.
    /// `explicit`: link read from the `.meta.json` or from the line (`parent_tool_use_id`); 0: inferred from the
    /// call's result on the parent session's side ("agentId: …") or from the `parentUuid` chain, replaced by an explicit link.
    static let v22 = """
    CREATE TABLE subagent_links(
      session_id TEXT NOT NULL, subagent_id TEXT NOT NULL,
      tool_use_id TEXT, description TEXT, explicit INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY(session_id, subagent_id)
    ) WITHOUT ROWID;
    """

    /// Session waiting for the user: what Claude Code writes in its registry (`status` = `waiting`,
    /// `waitingFor` = `permission prompt`, `input needed`…) and since when the status has changed.
    static let v20 = """
    ALTER TABLE live_processes ADD COLUMN waiting_for TEXT;
    ALTER TABLE live_processes ADD COLUMN status_since INTEGER;
    """

    /// Claude Code hooks (`agco hook`, `AgentHooks`): what they learned about each session (waiting, end of
    /// turn, background tasks, failure, last time brought to the front), kept across daemon restarts so that
    /// hibernation still respects background tasks. And the room messages to deliver on the next turn.
    static let v24 = """
    CREATE TABLE session_hooks(
      session_id TEXT PRIMARY KEY, config_dir TEXT, pid INTEGER,
      waiting_for TEXT, waiting_at INTEGER, prompt_at INTEGER, stop_at INTEGER,
      background_tasks INTEGER NOT NULL DEFAULT 0, background_desc TEXT, last_message TEXT,
      failure TEXT, failure_at INTEGER, focused_at INTEGER, updated_at INTEGER NOT NULL
    );
    CREATE TABLE room_inbox(
      id INTEGER PRIMARY KEY, room_id TEXT NOT NULL, session_id TEXT NOT NULL, author TEXT NOT NULL, text TEXT NOT NULL,
      created_at INTEGER NOT NULL, delivered_at INTEGER
    );
    CREATE INDEX room_inbox_pending ON room_inbox(session_id, delivered_at);
    """

    /// Team space messages delivered to their thread's session, through the same queue as rooms: `source`
    /// tells the two apart for the header of the delivered context.
    static let v25 = """
    ALTER TABLE room_inbox ADD COLUMN source TEXT NOT NULL DEFAULT 'salle';
    """

    /// Team space message a delivery comes from (`<bus>/<stream>/<sequence>`): a session does not receive
    /// the same one twice, even when it arrived by two paths (held thread, reserved first message, broadcast).
    static let v26 = """
    ALTER TABLE room_inbox ADD COLUMN ref TEXT;
    CREATE UNIQUE INDEX room_inbox_ref ON room_inbox(session_id, ref) WHERE ref IS NOT NULL;
    """

    /// Stored values in English (the project moved from French to English). Every value the code writes and
    /// compares, local to this Mac, is renamed: CHECK constraints need a table rebuild (SQLite cannot alter one),
    /// done the documented way (new table, copy, drop, rename, indexes again) with the same ids, so foreign keys,
    /// `copy_uuids`, `messages.copy_id` and the `search_fts` index (external content keyed by `search_docs.rowid`)
    /// stay valid. GRDB runs the migration with foreign keys off and checks them before committing.
    /// Not renamed: what other Macs or the team space server read (Codable keys inside the settings JSON, bus
    /// names, room markers), and the JSON keys the model writes (`titre`, `resume`… in the prompt files).
    /// Why a team-space message reached this session (`BusDelivery.claim`): written above the message in the
    /// delivered context, so that a session handed a topic knows whether it is its own.
    static let v28 = """
    ALTER TABLE room_inbox ADD COLUMN route TEXT;
    """

    /// A thread the user gave to a session by hand (`agco bus hand`, "Give to…"): that session keeps it, before the
    /// sessions of this Mac that wrote in it.
    static let v29 = """
    ALTER TABLE bus_threads ADD COLUMN handed_at INTEGER;
    """

    /// Processes left running by closed sessions and stopped by the daemon (`LeftoverCleaner`), kept 14 days for
    /// the history and the weekly recap: one row per tree stopped (its root: process name and short command line),
    /// with the memory its processes held just before the signal (footprint as in Activity Monitor, and resident
    /// size), counted only for the processes that ended.
    static let v30 = """
    CREATE TABLE leftover_kills(
      id INTEGER PRIMARY KEY, at INTEGER NOT NULL, pid INTEGER NOT NULL, proc_start INTEGER NOT NULL,
      name TEXT NOT NULL, command TEXT, session_id TEXT, freed_bytes INTEGER NOT NULL, rss_bytes INTEGER NOT NULL,
      processes INTEGER NOT NULL, reason TEXT NOT NULL CHECK(reason IN ('manual','auto'))
    );
    CREATE INDEX leftover_kills_at ON leftover_kills(at);
    """

    /// Sleeps and wakes, append-only (`SleepHistory`): `sleep_states` only holds the sessions asleep right now and
    /// loses its row when a session wakes up, so it cannot say what happened over a week. Kept 14 days for the
    /// weekly recap. The sessions asleep at migration time are carried over (those with a measured memory: a session
    /// left asleep after a restart freed nothing). `sleep_history.since` dates the start of the history.
    static let v31 = """
    CREATE TABLE sleep_history(
      id INTEGER PRIMARY KEY, at INTEGER NOT NULL, session_id TEXT NOT NULL,
      event TEXT NOT NULL CHECK(event IN ('sleep','wake')), reason TEXT CHECK(reason IN ('manual','auto')),
      freed_bytes INTEGER
    );
    CREATE INDEX sleep_history_at ON sleep_history(at);
    INSERT INTO sleep_history(at, session_id, event, reason, freed_bytes)
      SELECT slept_at, session_id, 'sleep', reason, freed_bytes FROM sleep_states
      WHERE slept_at IS NOT NULL AND freed_bytes IS NOT NULL AND reason IN ('manual','auto');
    INSERT OR REPLACE INTO settings(key, value) VALUES('sleep_history.since', CAST(CAST((julianday('now') - 2440587.5) * 86400000 AS INTEGER) AS TEXT));
    """

    /// Live sessions that say they are working while nothing comes out (`StallDetector`): last write to their
    /// transcript, and when the daemon noticed. Live state, emptied when the daemon starts.
    static let v32 = """
    CREATE TABLE session_stalls(
      session_id TEXT PRIMARY KEY, last_output_at INTEGER NOT NULL, detected_at INTEGER NOT NULL, notified_at INTEGER
    );
    """

    /// Bus threads waiting for this Mac's reply (`BusStore.awaitingSQL`): `awaiting` counts the messages addressed to it
    /// since it last wrote in the thread; `dismissed_upto` is the date of the last message when the user closed the
    /// thread without replying.
    static let v33 = """
    ALTER TABLE bus_threads ADD COLUMN awaiting INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE bus_threads ADD COLUMN dismissed_upto INTEGER;
    """

    /// Weekly projections as they were shown, one per hour and per window, kept to measure their error once the
    /// week is over (`QuotaMargin.measured`).
    static let v35 = """
    CREATE TABLE quota_projections(
      profile_id INTEGER NOT NULL, "window" TEXT NOT NULL, made_at INTEGER NOT NULL, resets_at INTEGER NOT NULL,
      used REAL NOT NULL, projected_use REAL NOT NULL,
      PRIMARY KEY(profile_id, "window", made_at)
    );
    CREATE INDEX quota_readings_profile ON quota_readings(profile_id, "window", read_at);
    """

    /// A team message woke a session that may not reply on its own (`RoomInbox.wakeNotice`): who is owed a reply, in
    /// which thread (`room_inbox.room_id`), since when. Cleared when the user types in the session or a reply goes out
    /// in that thread.
    static let v36 = """
    ALTER TABLE session_hooks ADD COLUMN owed_from TEXT;
    ALTER TABLE session_hooks ADD COLUMN owed_room TEXT;
    ALTER TABLE session_hooks ADD COLUMN owed_at INTEGER;
    """

    /// When the session was closed (`SessionEnds`), nil while it runs.
    static let v37 = """
    ALTER TABLE sessions ADD COLUMN ended_at INTEGER;
    """

    /// Session put aside by the user (`SessionArchive`): since when.
    static let v38 = """
    ALTER TABLE sessions ADD COLUMN archived_at INTEGER;
    """

    /// Numbers of the open items, never given twice (AUTOINCREMENT): a session refers to an item by its number
    /// (`agco point --id`) while the journal rewrites the list, and SQLite otherwise hands the number of a deleted last
    /// row to the next one.
    static let v39 = """
    CREATE TABLE open_points_new(
      id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, text TEXT NOT NULL,
      origin TEXT NOT NULL CHECK(origin IN ('machine','user')),
      done INTEGER NOT NULL DEFAULT 0, run_id INTEGER REFERENCES llm_runs(id),
      created_at INTEGER, done_at INTEGER
    );
    INSERT INTO open_points_new(id, session_id, text, origin, done, run_id, created_at, done_at)
    SELECT id, session_id, text, origin, done, run_id, created_at, done_at FROM open_points;
    DROP TABLE open_points;
    ALTER TABLE open_points_new RENAME TO open_points;
    CREATE INDEX open_points_session ON open_points(session_id);
    """

    /// Items the model returned with the number they were sent with ("[20418] Review the MR"): the number belongs to a
    /// row since replaced. Two passes, some carried two of them. `LLMEngine.withoutNumber` now removes it on arrival.
    static let v40 = String(repeating: """
    UPDATE open_points SET text=substr(text, instr(text, '] ') + 2)
    WHERE origin='machine' AND text GLOB '[[][0-9]*[]] ?*' AND trim(substr(text, 2, instr(text, '] ') - 2), '0123456789')='';

    """, count: 2)

    static let v27 = #"""
    -- llm_runs: status, task type, trigger, the interrupted marker, and the same values inside the job JSON.
    CREATE TABLE llm_runs_new(
      id INTEGER PRIMARY KEY, task_type TEXT, session_id TEXT, provider TEXT, model TEXT,
      prompt_version TEXT,
      tokens_in INTEGER, tokens_out INTEGER, cost_usd REAL, duration_ms INTEGER,
      status TEXT CHECK(status IN ('in_progress','ok','failed')), failure_reason TEXT,
      fallback_of INTEGER REFERENCES llm_runs(id), trigger TEXT, started_at INTEGER, finished_at INTEGER,
      job TEXT, input_messages INTEGER, input_last_ts INTEGER, truncated INTEGER NOT NULL DEFAULT 0
    );
    INSERT INTO llm_runs_new(id, task_type, session_id, provider, model, prompt_version, tokens_in, tokens_out, cost_usd,
      duration_ms, status, failure_reason, fallback_of, trigger, started_at, finished_at, job, input_messages, input_last_ts, truncated)
    SELECT id,
      CASE task_type WHEN 'titre' THEN 'title' WHEN 'rapport' THEN 'report' WHEN 'nettoyage' THEN 'cleanup'
        WHEN 'doublons' THEN 'duplicates' WHEN 'recherche' THEN 'search' ELSE task_type END,
      session_id, provider, model, prompt_version, tokens_in, tokens_out, cost_usd, duration_ms,
      CASE status WHEN 'en_cours' THEN 'in_progress' WHEN 'echec' THEN 'failed' ELSE status END,
      CASE failure_reason WHEN 'interrompue (démon arrêté)' THEN 'interrupted (daemon stopped)' ELSE failure_reason END,
      fallback_of,
      CASE trigger WHEN 'fond' THEN 'background' WHEN 'manuel' THEN 'manual' WHEN 'relance' THEN 'retry'
        WHEN 'reprise de l''existant (spec §13)' THEN 'import' ELSE trigger END,
      started_at, finished_at, job, input_messages, input_last_ts, truncated
    FROM llm_runs;
    UPDATE llm_runs_new SET job = json_set(job,
        '$.type', CASE json_extract(job, '$.type') WHEN 'titre' THEN 'title' WHEN 'rapport' THEN 'report'
          WHEN 'nettoyage' THEN 'cleanup' WHEN 'doublons' THEN 'duplicates' WHEN 'recherche' THEN 'search'
          ELSE json_extract(job, '$.type') END,
        '$.trigger', CASE json_extract(job, '$.trigger') WHEN 'fond' THEN 'background' WHEN 'manuel' THEN 'manual'
          WHEN 'relance' THEN 'retry' ELSE json_extract(job, '$.trigger') END)
      WHERE json_valid(job) AND json_type(job, '$.type') = 'text' AND json_type(job, '$.trigger') = 'text';
    DROP TABLE llm_runs;
    ALTER TABLE llm_runs_new RENAME TO llm_runs;
    CREATE INDEX llm_runs_session ON llm_runs(session_id, task_type, id);
    CREATE INDEX llm_runs_status ON llm_runs(status, started_at);

    UPDATE routing SET task_type = CASE task_type WHEN 'titre' THEN 'title' WHEN 'rapport' THEN 'report'
      WHEN 'nettoyage' THEN 'cleanup' WHEN 'doublons' THEN 'duplicates' WHEN 'recherche' THEN 'search' END
      WHERE task_type IN ('titre','rapport','nettoyage','doublons','recherche');
    UPDATE analysis_results SET kind = CASE kind WHEN 'rapport' THEN 'report' WHEN 'nettoyage' THEN 'cleanup'
      WHEN 'doublons' THEN 'duplicates' WHEN 'recherche' THEN 'search' END
      WHERE kind IN ('rapport','nettoyage','doublons','recherche');

    -- Two-layer texts and open items.
    CREATE TABLE text_fields_new(
      session_id TEXT NOT NULL,
      field TEXT NOT NULL CHECK(field IN ('title','summary','journal','tags','notes')),
      generated_value TEXT, generated_run_id INTEGER REFERENCES llm_runs(id), generated_at INTEGER,
      user_value TEXT, user_at INTEGER,
      PRIMARY KEY(session_id, field)
    );
    INSERT INTO text_fields_new(session_id, field, generated_value, generated_run_id, generated_at, user_value, user_at)
    SELECT session_id, CASE field WHEN 'titre' THEN 'title' WHEN 'resume' THEN 'summary' WHEN 'etiquettes' THEN 'tags' ELSE field END,
      generated_value, generated_run_id, generated_at, user_value, user_at
    FROM text_fields;
    DROP TABLE text_fields;
    ALTER TABLE text_fields_new RENAME TO text_fields;

    CREATE TABLE open_points_new(
      id INTEGER PRIMARY KEY, session_id TEXT NOT NULL, text TEXT NOT NULL,
      origin TEXT NOT NULL CHECK(origin IN ('machine','user')),
      done INTEGER NOT NULL DEFAULT 0, run_id INTEGER REFERENCES llm_runs(id),
      created_at INTEGER, done_at INTEGER
    );
    INSERT INTO open_points_new(id, session_id, text, origin, done, run_id, created_at, done_at)
    SELECT id, session_id, text, CASE origin WHEN 'utilisateur' THEN 'user' ELSE origin END, done, run_id, created_at, done_at
    FROM open_points;
    DROP TABLE open_points;
    ALTER TABLE open_points_new RENAME TO open_points;
    CREATE INDEX open_points_session ON open_points(session_id);

    -- Full-text documents: same rowids, so search_fts needs no rebuild.
    CREATE TABLE search_docs_new(
      rowid INTEGER PRIMARY KEY,
      session_id TEXT NOT NULL,
      message_uuid TEXT NOT NULL,
      kind TEXT CHECK(kind IN ('prompt','response','tool')),
      ts INTEGER,
      body TEXT
    );
    INSERT INTO search_docs_new(rowid, session_id, message_uuid, kind, ts, body)
    SELECT rowid, session_id, message_uuid, CASE kind WHEN 'reponse' THEN 'response' WHEN 'outil' THEN 'tool' ELSE kind END, ts, body
    FROM search_docs;
    DROP TABLE search_docs;
    ALTER TABLE search_docs_new RENAME TO search_docs;
    CREATE INDEX search_docs_message ON search_docs(message_uuid);
    CREATE INDEX search_docs_session ON search_docs(session_id);

    -- Session copies: same ids, so copy_uuids and messages.copy_id keep pointing to them.
    CREATE TABLE session_copies_new(
      id INTEGER PRIMARY KEY,
      session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      profile_id INTEGER NOT NULL REFERENCES profiles(id),
      transcript_path TEXT UNIQUE NOT NULL,
      is_subagent INTEGER NOT NULL DEFAULT 0,
      subagent_id TEXT,
      byte_cursor INTEGER NOT NULL DEFAULT 0, size INTEGER, head_hash TEXT,
      uuid_count INTEGER NOT NULL DEFAULT 0,
      state TEXT CHECK(state IN ('identical','behind','diverged','gone')),
      cc_version TEXT, last_ingested_at INTEGER
    );
    INSERT INTO session_copies_new(id, session_id, profile_id, transcript_path, is_subagent, subagent_id, byte_cursor, size,
      head_hash, uuid_count, state, cc_version, last_ingested_at)
    SELECT id, session_id, profile_id, transcript_path, is_subagent, subagent_id, byte_cursor, size, head_hash, uuid_count,
      CASE state WHEN 'identique' THEN 'identical' WHEN 'en_retard' THEN 'behind' WHEN 'divergente' THEN 'diverged'
        WHEN 'disparu' THEN 'gone' ELSE state END,
      cc_version, last_ingested_at
    FROM session_copies;
    DROP TABLE session_copies;
    ALTER TABLE session_copies_new RENAME TO session_copies;
    CREATE INDEX session_copies_session ON session_copies(session_id);

    UPDATE files_touched SET op = CASE op WHEN 'lecture' THEN 'read' WHEN 'modification' THEN 'edit' WHEN 'ecriture' THEN 'write' END
      WHERE op IN ('lecture','modification','ecriture');

    -- Sleep, rooms.
    CREATE TABLE sleep_states_new(
      session_id TEXT PRIMARY KEY, slept_at INTEGER, resume_command TEXT, cwd TEXT,
      profile_id INTEGER, note TEXT, reason TEXT CHECK(reason IN ('manual','auto')), freed_bytes INTEGER,
      tty TEXT, name TEXT
    );
    INSERT INTO sleep_states_new(session_id, slept_at, resume_command, cwd, profile_id, note, reason, freed_bytes, tty, name)
    SELECT session_id, slept_at, resume_command, cwd, profile_id, note, CASE reason WHEN 'manuel' THEN 'manual' ELSE reason END,
      freed_bytes, tty, name
    FROM sleep_states;
    DROP TABLE sleep_states;
    ALTER TABLE sleep_states_new RENAME TO sleep_states;

    UPDATE rooms SET stop_reason = 'manual' WHERE stop_reason = 'manuel';
    UPDATE room_invites SET status = CASE status WHEN 'attente' THEN 'pending' WHEN 'acceptee' THEN 'accepted'
      WHEN 'refusee' THEN 'declined' WHEN 'retiree' THEN 'left' END
      WHERE status IN ('attente','acceptee','refusee','retiree');
    UPDATE room_guests SET status = CASE status WHEN 'attente' THEN 'pending' WHEN 'acceptee' THEN 'accepted'
      WHEN 'refusee' THEN 'declined' WHEN 'retiree' THEN 'left' END
      WHERE status IN ('attente','acceptee','refusee','retiree');

    -- Delivery queue: the column default changes too.
    CREATE TABLE room_inbox_new(
      id INTEGER PRIMARY KEY, room_id TEXT NOT NULL, session_id TEXT NOT NULL, author TEXT NOT NULL, text TEXT NOT NULL,
      created_at INTEGER NOT NULL, delivered_at INTEGER, source TEXT NOT NULL DEFAULT 'room', ref TEXT
    );
    INSERT INTO room_inbox_new(id, room_id, session_id, author, text, created_at, delivered_at, source, ref)
    SELECT id, room_id, session_id, author, text, created_at, delivered_at, CASE source WHEN 'salle' THEN 'room' ELSE source END, ref
    FROM room_inbox;
    DROP TABLE room_inbox;
    ALTER TABLE room_inbox_new RENAME TO room_inbox;
    CREATE INDEX room_inbox_pending ON room_inbox(session_id, delivered_at);
    CREATE UNIQUE INDEX room_inbox_ref ON room_inbox(session_id, ref) WHERE ref IS NOT NULL;

    UPDATE bus_autoreplies SET status = CASE status WHEN 'en_cours' THEN 'in_progress' WHEN 'brouillon' THEN 'draft'
      WHEN 'repris' THEN 'used' WHEN 'ecarte' THEN 'dismissed' WHEN 'envoye' THEN 'sent' WHEN 'echec' THEN 'failed'
      WHEN 'ignore' THEN 'skipped' END
      WHERE status IN ('en_cours','brouillon','repris','ecarte','envoye','echec','ignore');

    -- Team matches.
    CREATE TABLE team_matches_new(
      id INTEGER PRIMARY KEY,
      my_session TEXT NOT NULL, other_person TEXT NOT NULL, other_session TEXT NOT NULL,
      repo TEXT, kind TEXT NOT NULL CHECK(kind IN ('ticket','branch','files','words')), score REAL, evidence TEXT,
      my_title TEXT, other_name TEXT, other_title TEXT, other_branch TEXT,
      first_seen INTEGER NOT NULL, last_seen INTEGER NOT NULL,
      verdict TEXT CHECK(verdict IN ('true','false')), verdict_at INTEGER,
      UNIQUE(my_session, other_person, other_session)
    );
    INSERT INTO team_matches_new(id, my_session, other_person, other_session, repo, kind, score, evidence, my_title, other_name,
      other_title, other_branch, first_seen, last_seen, verdict, verdict_at)
    SELECT id, my_session, other_person, other_session, repo,
      CASE kind WHEN 'branche' THEN 'branch' WHEN 'fichiers' THEN 'files' WHEN 'mots' THEN 'words' ELSE kind END,
      score, evidence, my_title, other_name, other_title, other_branch, first_seen, last_seen,
      CASE verdict WHEN 'vrai' THEN 'true' WHEN 'faux' THEN 'false' ELSE verdict END, verdict_at
    FROM team_matches;
    DROP TABLE team_matches;
    ALTER TABLE team_matches_new RENAME TO team_matches;
    CREATE INDEX team_matches_seen ON team_matches(last_seen);

    -- Settings: keys of this Mac only (the JSON inside is left as is: other Macs and the server read those keys).
    UPDATE settings SET key = CASE key WHEN 'espace.comptes' THEN 'space.accounts' WHEN 'espace.ancres' THEN 'space.anchors'
      WHEN 'espace.tetes' THEN 'space.heads' WHEN 'espace.secrets' THEN 'space.secret_names'
      WHEN 'bus.espace.off' THEN 'bus.space.off' WHEN 'pair.identite' THEN 'peer.identity' WHEN 'pair.relais' THEN 'peer.relays' END
      WHERE key IN ('espace.comptes','espace.ancres','espace.tetes','espace.secrets','bus.espace.off','pair.identite','pair.relais');
    UPDATE settings SET key = 'space.replay.' || substr(key, 14) WHERE key GLOB 'espace.rejeu.*';
    UPDATE settings SET value = CASE trim(value, '"') WHEN 'econome' THEN '"thrifty"' WHEN 'equilibre' THEN '"balanced"'
      WHEN 'large' THEN '"wide"' WHEN 'heures' THEN '"hours"' END
      WHERE key = 'hibernation.policy' AND trim(value, '"') IN ('econome','equilibre','large','heures');
    UPDATE settings SET value = CASE trim(value, '"') WHEN 'douce' THEN '"gentle"' WHEN 'normale' THEN '"normal"'
      WHEN 'forte' THEN '"strong"' END
      WHERE key = 'hibernation.sensitivity' AND trim(value, '"') IN ('douce','normale','forte');
    """#

    static let v18 = """
    CREATE TABLE team_matches(
      id INTEGER PRIMARY KEY,
      my_session TEXT NOT NULL, other_person TEXT NOT NULL, other_session TEXT NOT NULL,
      repo TEXT, kind TEXT NOT NULL CHECK(kind IN ('ticket','branche','fichiers','mots')), score REAL, evidence TEXT,
      my_title TEXT, other_name TEXT, other_title TEXT, other_branch TEXT,
      first_seen INTEGER NOT NULL, last_seen INTEGER NOT NULL,
      verdict TEXT CHECK(verdict IN ('vrai','faux')), verdict_at INTEGER,
      UNIQUE(my_session, other_person, other_session)
    );
    CREATE INDEX team_matches_seen ON team_matches(last_seen);
    CREATE TABLE team_published(
      session_id TEXT PRIMARY KEY, bus TEXT NOT NULL, key TEXT NOT NULL, hash TEXT NOT NULL, published_at INTEGER NOT NULL
    );
    """

    /// Agent Burn-style Quotas view: cache breakdown of each response, to price usage
    /// at API rates (a cache write costs 1.25× or 2× the input, a read 0.05× to 0.1×).
    /// `tokens_in` stays the total; these columns are shares of it. NULL: response indexed before this version.
    /// v9: each account seen in a folder (`AccountSwitch`), to notice who switches accounts with `/login`
    /// instead of keeping one folder per account. The quota samples already kept give the accounts seen before;
    /// their e-mail is only known for the current account (the account file only keeps that one).

    /// v10: usage reads (Quotas view: 30 days per profile, sessions of the last 5 hours) only
    /// read count columns, but `text` comes before them in the row: SQLite scanned the text of
    /// every response, 10 to 20 s for 30 days (measured on 2026-11-22, 218 MB database). A covering index answers
    /// alone (0.3 s). It replaces `messages_usage`, which it contains.
    /// Rooms: discussions between live sessions of the same account, led by a facilitator session launched by
    /// the app (`--session-id` set in advance). The thread is read back from the facilitator's transcript.
    /// Room budget at API rates: alert at 80%, then the facilitator is put to sleep (room stopped).
    /// v13: copies made by "Demander à cette session…" (`SessionAsk`). Never ingested; moved to the
    /// trash once their cache has expired.
    /// Bus automatic replies (`BusAutoReply`): one row per received message handled, with the draft,
    /// its cost and what became of it. Also used for the per-sender, per-day cap.
    static let v14 = """
    CREATE TABLE bus_autoreplies (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      bus_id TEXT NOT NULL,
      thread TEXT NOT NULL,
      sender TEXT NOT NULL,
      session_id TEXT NOT NULL,
      mode TEXT NOT NULL,
      msg_seq INTEGER NOT NULL,
      status TEXT NOT NULL,
      draft TEXT,
      failure TEXT,
      cost_usd REAL,
      created_at INTEGER NOT NULL,
      done_at INTEGER
    );
    CREATE INDEX bus_autoreplies_thread ON bus_autoreplies(bus_id, thread, created_at);
    CREATE INDEX bus_autoreplies_sender ON bus_autoreplies(sender, created_at);
    """

    static let v13 = """
    CREATE TABLE ask_forks (
      fork_id TEXT PRIMARY KEY,
      session_id TEXT NOT NULL,
      config_dir TEXT NOT NULL,
      created_at INTEGER NOT NULL,
      last_used_at INTEGER NOT NULL
    );
    CREATE INDEX ask_forks_session ON ask_forks(session_id, last_used_at);
    """

    static let v12 = """
    ALTER TABLE rooms ADD COLUMN max_usd REAL;
    ALTER TABLE rooms ADD COLUMN warned_at INTEGER;
    ALTER TABLE rooms ADD COLUMN stopped_at INTEGER;
    ALTER TABLE rooms ADD COLUMN stop_reason TEXT;
    """

    static let v11 = """
    CREATE TABLE rooms (
      id TEXT PRIMARY KEY,
      subject TEXT NOT NULL,
      animator_session_id TEXT NOT NULL UNIQUE,
      config_dir TEXT NOT NULL,
      cwd TEXT NOT NULL,
      participants TEXT NOT NULL,
      max_rounds INTEGER NOT NULL,
      created_at INTEGER NOT NULL
    );
    """

    static let v10 = """
    CREATE INDEX messages_usage_cover ON messages(ts, copy_id, session_id, model, tokens_in, tokens_out, cache_write, cache_write_1h, cache_read)
      WHERE tokens_in IS NOT NULL;
    DROP INDEX IF EXISTS messages_usage;
    """

    /// A profile is a folder, but quotas belong to an account: two folders can carry the same account,
    /// and a folder can switch accounts after a `/login`. Each sample keeps the profile's account at sampling time;
    /// NULL: older sample, attached to the profile's account the first time that account is read.
    static let v9 = """
    CREATE TABLE profile_accounts(
      profile_id INTEGER NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
      account_uuid TEXT NOT NULL,
      email TEXT,
      first_seen INTEGER NOT NULL,
      last_seen INTEGER NOT NULL,
      ignored INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY(profile_id, account_uuid)
    );
    INSERT OR IGNORE INTO profile_accounts(profile_id, account_uuid, first_seen, last_seen)
      SELECT q.profile_id, q.account_uuid, min(q.read_at), max(q.read_at)
      FROM quota_readings q JOIN profiles p ON p.id = q.profile_id
      WHERE q.account_uuid IS NOT NULL GROUP BY q.profile_id, q.account_uuid;
    UPDATE profile_accounts SET email = (SELECT p.account_email FROM profiles p
      WHERE p.id = profile_accounts.profile_id AND p.account_uuid = profile_accounts.account_uuid);
    """

    static let v8 = """
    ALTER TABLE profiles ADD COLUMN account_uuid TEXT;
    ALTER TABLE profiles ADD COLUMN account_email TEXT;
    ALTER TABLE quota_readings ADD COLUMN account_uuid TEXT;
    CREATE INDEX quota_readings_account ON quota_readings(account_uuid, read_at);
    """

    static let v7 = """
    ALTER TABLE messages ADD COLUMN cache_write INTEGER;
    ALTER TABLE messages ADD COLUMN cache_write_1h INTEGER;
    ALTER TABLE messages ADD COLUMN cache_read INTEGER;
    CREATE INDEX messages_usage ON messages(ts) WHERE tokens_in IS NOT NULL;
    """

    /// Milestone 7: one send per entity and per destination ("Renvoyer" updates the row), title sent.
    static let v6 = """
    ALTER TABLE exports ADD COLUMN title TEXT;
    ALTER TABLE exports ADD COLUMN updated_at INTEGER;
    CREATE UNIQUE INDEX exports_entity ON exports(entity_kind, entity_id, destination);
    """

    /// Milestone 5: message scope, correspondent and unread counts of threads.
    /// `last_read_seq` holds the timestamp (ms) of the last message read: messages read back from the logs
    /// have no NATS sequence.
    static let v5 = """
    ALTER TABLE bus_messages ADD COLUMN scope TEXT;
    CREATE INDEX bus_messages_thread ON bus_messages(bus_id, thread, ts);
    ALTER TABLE bus_threads ADD COLUMN remote TEXT;
    ALTER TABLE bus_threads ADD COLUMN kind TEXT;
    ALTER TABLE bus_threads ADD COLUMN updated_at INTEGER;
    ALTER TABLE bus_threads ADD COLUMN unread INTEGER NOT NULL DEFAULT 0;
    """

    /// Milestone 4: what is needed to rerun a task and recompute a log only on what has changed.
    static let v4 = """
    ALTER TABLE llm_runs ADD COLUMN job TEXT;
    ALTER TABLE llm_runs ADD COLUMN input_messages INTEGER;
    ALTER TABLE llm_runs ADD COLUMN input_last_ts INTEGER;
    ALTER TABLE llm_runs ADD COLUMN truncated INTEGER NOT NULL DEFAULT 0;
    CREATE INDEX llm_runs_session ON llm_runs(session_id, task_type, id);
    CREATE INDEX llm_runs_status ON llm_runs(status, started_at);
    CREATE INDEX analysis_results_created ON analysis_results(created_at);
    CREATE INDEX open_points_session ON open_points(session_id);
    """

    /// Milestone 3: subagents of all sessions in one query (app list), covering partial index.
    static let v3 = """
    CREATE INDEX messages_subagent ON messages(session_id, subagent_id, subagent_type, ts, model) WHERE subagent_id IS NOT NULL;
    """

    /// Milestone 1: fields needed for ingestion and the viewer.
    static let v2 = """
    ALTER TABLE messages ADD COLUMN is_meta INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE messages ADD COLUMN tool_result_len INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE messages ADD COLUMN tool_error INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE sessions ADD COLUMN cc_ai_title TEXT;
    ALTER TABLE sessions ADD COLUMN cc_custom_title TEXT;
    ALTER TABLE sessions ADD COLUMN cc_version TEXT;
    ALTER TABLE sessions ADD COLUMN cwd TEXT;
    CREATE INDEX messages_copy ON messages(copy_id);
    CREATE INDEX files_touched_path ON files_touched(path);
    """

    static let v1 = #"""
    -- Référentiel
    CREATE TABLE profiles(
      id INTEGER PRIMARY KEY,
      agent TEXT NOT NULL DEFAULT 'claude-code',
      config_dir TEXT UNIQUE NOT NULL,
      label TEXT,
      enabled INTEGER NOT NULL DEFAULT 1,
      discovered_at INTEGER
    );
    CREATE TABLE projects(id INTEGER PRIMARY KEY, cwd TEXT UNIQUE NOT NULL);
    CREATE TABLE project_policies(
      project_id INTEGER PRIMARY KEY REFERENCES projects(id) ON DELETE CASCADE,
      allowed_providers TEXT
    );

    -- Sessions : une session, N copies
    CREATE TABLE sessions(
      id TEXT PRIMARY KEY,
      project_id INTEGER REFERENCES projects(id),
      started_at INTEGER, last_message_at INTEGER,
      message_count INTEGER NOT NULL DEFAULT 0,
      subagent_count INTEGER NOT NULL DEFAULT 0,
      model_main TEXT,
      tokens_in INTEGER NOT NULL DEFAULT 0, tokens_out INTEGER NOT NULL DEFAULT 0, cost_usd REAL,
      git_branch TEXT,
      first_prompt TEXT,
      pinned INTEGER NOT NULL DEFAULT 0,
      deleted_at INTEGER
    );
    CREATE INDEX sessions_last ON sessions(last_message_at);
    CREATE INDEX sessions_project ON sessions(project_id);
    CREATE TABLE session_copies(
      id INTEGER PRIMARY KEY,
      session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      profile_id INTEGER NOT NULL REFERENCES profiles(id),
      transcript_path TEXT UNIQUE NOT NULL,
      is_subagent INTEGER NOT NULL DEFAULT 0,
      subagent_id TEXT,
      byte_cursor INTEGER NOT NULL DEFAULT 0, size INTEGER, head_hash TEXT,
      uuid_count INTEGER NOT NULL DEFAULT 0,
      state TEXT CHECK(state IN ('identique','en_retard','divergente','disparu')),
      cc_version TEXT, last_ingested_at INTEGER
    );
    CREATE INDEX session_copies_session ON session_copies(session_id);
    CREATE TABLE messages(
      uuid TEXT PRIMARY KEY,
      session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      parent_uuid TEXT,
      type TEXT, role TEXT, ts INTEGER, model TEXT, tokens_in INTEGER, tokens_out INTEGER,
      subagent_id TEXT, subagent_type TEXT,
      text TEXT,
      copy_id INTEGER REFERENCES session_copies(id) ON DELETE SET NULL,
      byte_offset INTEGER, cc_version TEXT
    );
    CREATE INDEX messages_session_ts ON messages(session_id, ts);
    -- Appartenance d'un uuid à chaque copie : base des états identique / en retard / divergente (§4.3).
    CREATE TABLE copy_uuids(
      copy_id INTEGER NOT NULL REFERENCES session_copies(id) ON DELETE CASCADE,
      uuid TEXT NOT NULL,
      PRIMARY KEY(copy_id, uuid)
    ) WITHOUT ROWID;
    CREATE TABLE tool_calls(
      id INTEGER PRIMARY KEY,
      message_uuid TEXT NOT NULL REFERENCES messages(uuid) ON DELETE CASCADE,
      tool_use_id TEXT, tool TEXT, summary TEXT
    );
    CREATE INDEX tool_calls_message ON tool_calls(message_uuid);
    CREATE TABLE files_touched(
      session_id TEXT NOT NULL, path TEXT NOT NULL, op TEXT NOT NULL,
      first_at INTEGER, last_at INTEGER, count INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY(session_id, path, op)
    );

    -- Index plein texte : prompts, réponses, appels d'outils
    CREATE TABLE search_docs(
      rowid INTEGER PRIMARY KEY,
      session_id TEXT NOT NULL,
      message_uuid TEXT NOT NULL,
      kind TEXT CHECK(kind IN ('prompt','reponse','outil')),
      ts INTEGER,
      body TEXT
    );
    CREATE INDEX search_docs_message ON search_docs(message_uuid);
    CREATE INDEX search_docs_session ON search_docs(session_id);
    CREATE VIRTUAL TABLE search_fts USING fts5(body, content='search_docs', content_rowid='rowid',
      tokenize="unicode61 remove_diacritics 2 tokenchars '_-./'");

    -- Textes à deux couches et points ouverts
    CREATE TABLE text_fields(
      session_id TEXT NOT NULL,
      field TEXT NOT NULL CHECK(field IN ('titre','resume','journal','etiquettes','notes')),
      generated_value TEXT, generated_run_id INTEGER REFERENCES llm_runs(id), generated_at INTEGER,
      user_value TEXT, user_at INTEGER,
      PRIMARY KEY(session_id, field)
    );
    CREATE TABLE open_points(
      id INTEGER PRIMARY KEY, session_id TEXT NOT NULL, text TEXT NOT NULL,
      origin TEXT NOT NULL CHECK(origin IN ('machine','utilisateur')),
      done INTEGER NOT NULL DEFAULT 0, run_id INTEGER REFERENCES llm_runs(id),
      created_at INTEGER, done_at INTEGER
    );

    -- État vivant
    CREATE TABLE live_processes(
      pid INTEGER NOT NULL, proc_start INTEGER NOT NULL, session_id TEXT, profile_id INTEGER,
      status TEXT, name TEXT, tty TEXT, cwd TEXT, version TEXT,
      iterm_session_id TEXT, iterm_window INTEGER, iterm_tab INTEGER,
      rss_bytes INTEGER, children_rss_bytes INTEGER, cpu_time_ms INTEGER, seen_at INTEGER,
      PRIMARY KEY(pid, proc_start)
    );
    CREATE TABLE sleep_states(
      session_id TEXT PRIMARY KEY, slept_at INTEGER, resume_command TEXT, cwd TEXT,
      profile_id INTEGER, note TEXT, reason TEXT CHECK(reason IN ('manuel','auto')), freed_bytes INTEGER,
      tty TEXT, name TEXT
    );
    CREATE TABLE iterm_snapshots(id INTEGER PRIMARY KEY, boot_epoch INTEGER, captured_at INTEGER, layout TEXT);
    CREATE INDEX iterm_snapshots_boot ON iterm_snapshots(boot_epoch, captured_at);

    -- Moteur LLM
    CREATE TABLE llm_runs(
      id INTEGER PRIMARY KEY, task_type TEXT, session_id TEXT, provider TEXT, model TEXT,
      prompt_version TEXT,
      tokens_in INTEGER, tokens_out INTEGER, cost_usd REAL, duration_ms INTEGER,
      status TEXT CHECK(status IN ('en_cours','ok','echec')), failure_reason TEXT,
      fallback_of INTEGER REFERENCES llm_runs(id), trigger TEXT, started_at INTEGER, finished_at INTEGER
    );
    CREATE TABLE routing(
      task_type TEXT PRIMARY KEY, chain TEXT NOT NULL,
      max_tokens INTEGER, max_cost_usd REAL, params TEXT
    );
    CREATE TABLE analysis_results(
      id INTEGER PRIMARY KEY, run_id INTEGER REFERENCES llm_runs(id), kind TEXT, scope TEXT,
      body_markdown TEXT, data TEXT, created_at INTEGER
    );
    CREATE TABLE exports(
      id INTEGER PRIMARY KEY, entity_kind TEXT, entity_id TEXT, destination TEXT,
      external_id TEXT, url TEXT, content_hash TEXT, sent_at INTEGER
    );

    -- Bus (module optionnel)
    CREATE TABLE bus_messages(
      bus_id TEXT NOT NULL, stream TEXT NOT NULL, seq INTEGER NOT NULL, subject TEXT, sender TEXT,
      recipient TEXT, thread TEXT, kind TEXT, ts INTEGER, text TEXT,
      PRIMARY KEY(bus_id, stream, seq)
    );
    CREATE VIRTUAL TABLE bus_fts USING fts5(text, content='bus_messages', tokenize="unicode61 remove_diacritics 2");
    CREATE TABLE bus_threads(
      bus_id TEXT NOT NULL, thread TEXT NOT NULL, subject TEXT, last_seq INTEGER, last_read_seq INTEGER,
      claimed_by TEXT, PRIMARY KEY(bus_id, thread)
    );

    -- Quotas
    CREATE TABLE quota_readings(
      id INTEGER PRIMARY KEY, profile_id INTEGER, "window" TEXT, utilization REAL, resets_at INTEGER,
      source TEXT CHECK(source IN ('endpoint','statusline')), read_at INTEGER
    );

    -- Divers
    CREATE TABLE ingest_errors(copy_id INTEGER, byte_offset INTEGER, reason TEXT, cc_version TEXT, at INTEGER);
    CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT);
    """#
}

public enum AgtDatabaseError: Error, CustomStringConvertible {
    case newerSchema(found: [String])
    public var description: String {
        switch self {
        case .newerSchema(let f):
            return L(format: "database from a newer schema than this daemon (unknown migrations: %@); update the app", f.joined(separator: ", "))
        }
    }
}

public enum AgtDatabase {
    static func configuration(readonly: Bool) -> Configuration {
        var c = Configuration()
        c.readonly = readonly
        c.foreignKeysEnabled = true
        c.busyMode = .timeout(5)
        c.prepareDatabase { db in
            if !readonly {
                try db.execute(sql: "PRAGMA synchronous=NORMAL; PRAGMA cache_size=-65536; PRAGMA temp_store=MEMORY; PRAGMA wal_autocheckpoint=8000")
                if let extra = ProcessInfo.processInfo.environment["AGT_PRAGMAS"] { try db.execute(sql: extra) }
            }
        }
        return c
    }

    /// Pre-migration backups kept. Each one is the whole database (480 MB in 2026-12), and only the latest is
    /// useful: going back to an older copy would lose everything the database has received since.
    public static let backupsKept = 1

    /// Opens the database for writing (daemon only): refuses a newer schema, backs up before migrating and
    /// keeps only the last `backupsKept` copies.
    public static func openWriter(paths: AgtPaths, knownMigrations: [String] = AgtSchema.migrationIDs) throws -> DatabasePool {
        try paths.ensureSupportDir()
        let url = paths.database
        let existed = FileManager.default.fileExists(atPath: url.path)
        let pool = try DatabasePool(path: url.path, configuration: configuration(readonly: false))
        let migrator = AgtSchema.migrator(upTo: knownMigrations.count)
        let applied = try pool.read { db in try migrator.appliedIdentifiers(db) }
        let unknown = applied.filter { !knownMigrations.contains($0) }
        if !unknown.isEmpty { throw AgtDatabaseError.newerSchema(found: unknown.sorted()) }
        let pending = knownMigrations.filter { !applied.contains($0) }
        let backingUp = existed && !applied.isEmpty && !pending.isEmpty
        // Backup and migrations happen before the socket opens: on a 300 MB database and a busy Mac, the
        // daemon stays silent for several minutes (seen with v21), and only the log says it is working.
        if backingUp {
            let bak = paths.backup(forVersion: applied.count)
            AgtLog.shared.info("schéma : copie de la base dans \(bak.lastPathComponent) avant \(pending.joined(separator: ", "))")
            let t0 = nowMs()
            if FileManager.default.fileExists(atPath: bak.path) { try FileManager.default.removeItem(at: bak) }
            let dest = try DatabaseQueue(path: bak.path)
            try pool.backup(to: dest)
            try dest.close()
            AgtPaths.chmod600(bak)
            AgtLog.shared.info("schéma : copie faite en \(nowMs() - t0) ms")
        }
        let t1 = nowMs()
        try migrator.migrate(pool)
        if backingUp {
            AgtLog.shared.info("schéma : \(pending.count) migration\(pending.count > 1 ? "s" : "") appliquée\(pending.count > 1 ? "s" : "") en \(nowMs() - t1) ms")
        }
        for f in [url.path, url.path + "-wal", url.path + "-shm"] {
            _ = Darwin.chmod(f, 0o600)
        }
        // At every daemon start, not only after a migration: copies left by earlier versions go too.
        pruneBackups(paths)
        MoveBackups.prune(supportDir: paths.supportDir)
        return pool
    }

    /// Runs once the migrations succeeded (a failure throws before): a failed migration leaves all copies in place. A copy that resists
    /// deletion does not prevent the daemon from starting.
    static func pruneBackups(_ paths: AgtPaths) {
        for old in paths.backups().dropFirst(backupsKept) {
            do {
                try FileManager.default.removeItem(at: old)
                AgtLog.shared.info("copie d'avant migration supprimée : \(old.lastPathComponent)")
            } catch {
                AgtLog.shared.warn("copie d'avant migration non supprimée : \(old.lastPathComponent) : \(error)")
            }
        }
    }

    /// Opens the database read-only (app, CLI).
    public static func openReader(paths: AgtPaths) throws -> DatabaseQueue {
        try DatabaseQueue(path: paths.database.path, configuration: configuration(readonly: true))
    }

    public static func schemaVersion(_ db: Database) throws -> Int {
        try AgtSchema.migrator.appliedIdentifiers(db).count
    }
}
