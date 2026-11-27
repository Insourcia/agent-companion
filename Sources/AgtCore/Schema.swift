import Foundation
import GRDB

/// Schéma de la base (spec §3). Chaque migration est versionnée ; la version du schéma est le nombre
/// de migrations connues. Ne jamais modifier une migration publiée : en ajouter une.
public enum AgtSchema {
    public static let migrationIDs = ["v1-socle", "v2-ingestion", "v3-interface", "v4-moteur", "v5-bus", "v6-destinations", "v7-cache", "v8-comptes", "v9-comptes-vus", "v10-conso", "v11-salles", "v12-budget-salles", "v13-questions", "v14-reponses-bus", "v15-agregats", "v16-performance", "v17-pression", "v18-equipe", "v19-salles-collegues", "v20-attente", "v21-effort", "v22-sous-agents", "v23-taches", "v24-hooks", "v25-remise-bus", "v26-premier-message"]
    public static var version: Int { migrationIDs.count }

    /// Tables d'état vivant, vidées au démarrage du démon (recalculées, jamais tenues pour vraies).
    public static let liveTables = ["live_processes"]

    public static var migrator: DatabaseMigrator { migrator(upTo: migrationIDs.count) }

    /// Migrateur limité aux `n` premières migrations (tests de montée de version).
    public static func migrator(upTo n: Int) -> DatabaseMigrator {
        var m = DatabaseMigrator()
        let all: [(String, String)] = [("v1-socle", v1)] + extraMigrations
        for (id, sql) in all.prefix(n) {
            m.registerMigration(id) { db in try db.execute(sql: sql) }
        }
        return m
    }

    /// Migrations suivantes, dans l'ordre ; leurs identifiants doivent figurer dans `migrationIDs`.
    static let extraMigrations: [(String, String)] = [("v2-ingestion", v2), ("v3-interface", v3), ("v4-moteur", v4), ("v5-bus", v5), ("v6-destinations", v6), ("v7-cache", v7), ("v8-comptes", v8), ("v9-comptes-vus", v9), ("v10-conso", v10), ("v11-salles", v11), ("v12-budget-salles", v12), ("v13-questions", v13), ("v14-reponses-bus", v14), ("v15-agregats", v15), ("v16-performance", v16), ("v17-pression", v17), ("v18-equipe", v18), ("v19-salles-collegues", v19), ("v20-attente", v20), ("v21-effort", v21), ("v22-sous-agents", v22), ("v23-taches", v23), ("v24-hooks", v24), ("v25-remise-bus", v25), ("v26-premier-message", v26)]

    /// Index couvrant des agrégats d'une session (`Ingester.updateAggregates`) : sans lui, chaque fin de fichier
    /// relisait toutes les lignes de la session, texte compris (38 000 messages, une vingtaine de secondes à froid,
    /// l'écrivain tenu pendant ce temps). ~20 Mo pour 264 000 messages.
    static let v15 = """
    CREATE INDEX messages_aggregates ON messages(session_id, subagent_id, type, is_meta, model, ts, tokens_in, tokens_out);
    """

    /// Vue Performance : une mesure par minute de chaque session vivante et du Mac, gardée 7 jours
    /// (`PerfSampler`). CPU en part d'un cœur sur la minute (100 = un cœur plein).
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

    /// Pression mémoire de macOS à chaque relevé du Mac (écart 93) : mémoire libre en % (`kern.memorystatus_level`)
    /// et niveau d'alerte (1, 2, 4). L'hibernation adaptative s'en sert, la vue Performance la trace.
    static let v17 = """
    ALTER TABLE perf_system ADD COLUMN free_pct INTEGER;
    ALTER TABLE perf_system ADD COLUMN pressure_level INTEGER;
    """

    /// Équipe, étape « observer » : rapprochements avec les sessions des
    /// collègues (une ligne par paire, première et dernière fois vue : pas d'historique horaire), et cartes publiées
    /// par ce Mac dans le seau, pour ne republier qu'au changement et retirer celles qui ne doivent plus y être.
    /// v19 : salles entre collègues (`RoomRemote`). `room_invites` : invitations envoyées par ce Mac (hôte) ;
    /// `room_guests` : invitations reçues (invité), avec la session choisie, le plafond et ce qui a été dépensé.
    /// `ask_forks.scope` : une copie servie à une salle de collègue n'est jamais resservie à une autre question
    /// (ni l'inverse) : la salle ne voit pas les questions privées posées à la session.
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

    /// Conseil d'effort repris d'Agent Burn Custom (6c85e2e) : Claude Code note sur chaque réponse l'effort du tour
    /// (`perTurnEffort`, sinon `effort` : low, medium, high, xhigh, max) et la part de réflexion de la sortie
    /// (`usage.output_tokens_details.thinking_tokens`). NULL : réponse indexée avant cette version, ou écrite par
    /// un Claude Code qui ne les notait pas. L'index couvrant de v10 les reprend, pour que les lectures de
    /// consommation restent servies par l'index seul.
    static let v21 = """
    ALTER TABLE messages ADD COLUMN effort TEXT;
    ALTER TABLE messages ADD COLUMN thinking_tokens INTEGER;
    DROP INDEX IF EXISTS messages_usage_cover;
    CREATE INDEX messages_usage_cover ON messages(ts, copy_id, session_id, model, tokens_in, tokens_out, cache_write, cache_write_1h, cache_read, effort, thinking_tokens)
      WHERE tokens_in IS NOT NULL;
    """

    /// Mutations de la liste de tâches native (`TaskCreate`, `TaskUpdate`, `TodoWrite`), une ou plusieurs par message,
    /// rejouées dans l'ordre des messages par `TaskList` : elles suivent le message (réindexation, reprise).
    static let v23 = """
    CREATE TABLE task_ops(
      message_uuid TEXT NOT NULL, seq INTEGER NOT NULL,
      kind TEXT NOT NULL CHECK(kind IN ('create','update','todos','todo')),
      task_id TEXT, subject TEXT, status TEXT, active_form TEXT,
      PRIMARY KEY(message_uuid, seq)
    ) WITHOUT ROWID;
    """

    /// Rattachement d'un sous-agent à l'appel d'outil (`Task`, `Agent`) qui l'a lancé, et sa description.
    /// `explicit` : lien lu dans le `.meta.json` ou sur la ligne (`parent_tool_use_id`) ; 0 : déduit du résultat
    /// de l'appel côté session mère (« agentId: … ») ou de la chaîne `parentUuid`, remplacé par un lien explicite.
    static let v22 = """
    CREATE TABLE subagent_links(
      session_id TEXT NOT NULL, subagent_id TEXT NOT NULL,
      tool_use_id TEXT, description TEXT, explicit INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY(session_id, subagent_id)
    ) WITHOUT ROWID;
    """

    /// Session qui attend l'utilisateur : ce que Claude Code écrit dans son registre (`status` = `waiting`,
    /// `waitingFor` = `permission prompt`, `input needed`…) et depuis quand l'état a changé.
    static let v20 = """
    ALTER TABLE live_processes ADD COLUMN waiting_for TEXT;
    ALTER TABLE live_processes ADD COLUMN status_since INTEGER;
    """

    /// Hooks de Claude Code (`agco hook`, `AgentHooks`) : ce qu'ils ont appris de chaque session (attente, fin de
    /// tour, tâches de fond, échec, dernier passage au premier plan), gardé au redémarrage du démon pour que
    /// l'hibernation respecte encore les tâches de fond. Et les messages de salle à remettre au tour suivant.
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

    /// Messages de l'espace d'équipe remis à la session de leur fil, par la même file que les salles : `source`
    /// distingue les deux pour l'en-tête du contexte remis.
    static let v25 = """
    ALTER TABLE room_inbox ADD COLUMN source TEXT NOT NULL DEFAULT 'salle';
    """

    /// Message de l'espace d'équipe d'où vient une remise (`<bus>/<flux>/<séquence>`) : une session ne reçoit pas
    /// deux fois le même, même quand il est arrivé par deux chemins (fil tenu, premier message réservé, diffusion).
    static let v26 = """
    ALTER TABLE room_inbox ADD COLUMN ref TEXT;
    CREATE UNIQUE INDEX room_inbox_ref ON room_inbox(session_id, ref) WHERE ref IS NOT NULL;
    """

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

    /// Vue Quotas façon Agent Burn : ventilation du cache de chaque réponse, pour chiffrer la consommation
    /// au tarif API (une écriture de cache vaut 1,25× ou 2× l'entrée, une lecture 0,05× à 0,1×).
    /// `tokens_in` reste le total ; ces colonnes en sont des parts. NULL : réponse indexée avant cette version.
    /// v9 : chaque compte vu dans un dossier (`AccountSwitch`), pour remarquer qui change de compte par `/login`
    /// au lieu de garder un dossier par compte. Les relevés de quota déjà gardés donnent les comptes vus avant ;
    /// leur e-mail n'est connu que pour le compte du moment (le fichier de compte ne garde que lui).

    /// v10 : les lectures de consommation (vue Quotas : 30 jours par profil, sessions des 5 dernières heures) ne
    /// lisent que des colonnes de compte, mais `text` les précède dans la ligne : SQLite parcourait le texte de
    /// chaque réponse, 10 à 20 s pour 30 jours (mesuré le 2026-11-22, base de 218 Mo). Un index couvrant y répond
    /// seul (0,3 s). Il remplace `messages_usage`, qu'il contient.
    /// Salles : discussions entre sessions vivantes du même compte, menées par une session animatrice lancée par
    /// l'app (`--session-id` fixé d'avance). Le fil se relit dans le transcript de l'animatrice.
    /// Budget d'une salle au tarif API : alerte à 80 %, puis l'animatrice est endormie (salle arrêtée).
    /// v13 : copies faites par « Demander à cette session… » (`SessionAsk`). Jamais ingérées ; mises à la
    /// corbeille une fois leur cache expiré.
    /// Réponses automatiques du bus (`BusAutoReply`) : une ligne par message reçu traité, avec le brouillon,
    /// son coût et ce qu'il est devenu. Sert aussi au plafond par expéditeur et par jour.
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

    /// Un profil est un dossier, mais les quotas sont ceux d'un compte : deux dossiers peuvent porter le même compte,
    /// et un dossier changer de compte après un `/login`. Chaque relevé garde le compte du profil au moment du relevé ;
    /// NULL : relevé antérieur, rattaché au compte du profil à la première lecture de ce compte.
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

    /// Jalon 7 : un envoi par entité et par destination (« Renvoyer » met la ligne à jour), titre envoyé.
    static let v6 = """
    ALTER TABLE exports ADD COLUMN title TEXT;
    ALTER TABLE exports ADD COLUMN updated_at INTEGER;
    CREATE UNIQUE INDEX exports_entity ON exports(entity_kind, entity_id, destination);
    """

    /// Jalon 5 : portée des messages, correspondant et non-lus des fils.
    /// `last_read_seq` porte l'horodatage (ms) du dernier message lu : les messages relus dans les journaux
    /// n'ont pas de séquence NATS.
    static let v5 = """
    ALTER TABLE bus_messages ADD COLUMN scope TEXT;
    CREATE INDEX bus_messages_thread ON bus_messages(bus_id, thread, ts);
    ALTER TABLE bus_threads ADD COLUMN remote TEXT;
    ALTER TABLE bus_threads ADD COLUMN kind TEXT;
    ALTER TABLE bus_threads ADD COLUMN updated_at INTEGER;
    ALTER TABLE bus_threads ADD COLUMN unread INTEGER NOT NULL DEFAULT 0;
    """

    /// Jalon 4 : ce qu'il faut pour relancer une tâche et ne recalculer un journal que sur ce qui a bougé.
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

    /// Jalon 3 : sous-agents de toutes les sessions en une requête (liste de l'app), index partiel couvrant.
    static let v3 = """
    CREATE INDEX messages_subagent ON messages(session_id, subagent_id, subagent_type, ts, model) WHERE subagent_id IS NOT NULL;
    """

    /// Jalon 1 : champs nécessaires à l'ingestion et à la visionneuse.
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
            return "base d'un schéma plus récent que ce démon (migrations inconnues : \(f.joined(separator: ", "))) ; mettre l'app à jour"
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

    /// Copies d'avant migration gardées. Chacune est la base entière (300 Mo fin 2026-11), et seules les dernières
    /// servent : revenir à une copie plus ancienne ferait perdre tout ce que la base a reçu depuis.
    public static let backupsKept = 3

    /// Ouvre la base en écriture (démon seulement) : refuse un schéma plus récent, sauvegarde avant migration et ne
    /// garde que les `backupsKept` dernières copies.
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
        // Copie et migrations passent avant l'ouverture de la socket : sur une base de 300 Mo et un Mac chargé, le
        // démon reste muet plusieurs minutes (vécu avec la v21), et seul le journal dit qu'il travaille.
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
            pruneBackups(paths)
        }
        for f in [url.path, url.path + "-wal", url.path + "-shm"] {
            _ = Darwin.chmod(f, 0o600)
        }
        return pool
    }

    /// Après une migration réussie seulement : un échec laisse toutes les copies en place. Une copie qui résiste à la
    /// suppression n'empêche pas le démon de démarrer.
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

    /// Ouvre la base en lecture seule (app, CLI).
    public static func openReader(paths: AgtPaths) throws -> DatabaseQueue {
        try DatabaseQueue(path: paths.database.path, configuration: configuration(readonly: true))
    }

    public static func schemaVersion(_ db: Database) throws -> Int {
        try AgtSchema.migrator.appliedIdentifiers(db).count
    }
}
