use crate::{ConversationGrouper, FastSearchTokenizer};
use earpiece_types::*;
use parking_lot::Mutex;
use rusqlite::{params, Connection, OptionalExtension, Params, Row, TransactionBehavior};
use serde::{de::DeserializeOwned, Serialize};
use serde_json::Value;
use std::{
    collections::HashSet,
    path::{Path, PathBuf},
    time::Duration,
};

// Keep the on-disk names and column order of AearCore/Store.swift.
const SCHEMA: &str = r#"
CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS chunks (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            startMS INTEGER NOT NULL,
            durationMS INTEGER NOT NULL,
            day TEXT NOT NULL,
            filePath TEXT NOT NULL,
            byteCount INTEGER NOT NULL DEFAULT 0,
            deviceName TEXT NOT NULL DEFAULT '',
            droppedFrames INTEGER NOT NULL DEFAULT 0,
            audioState TEXT NOT NULL DEFAULT 'kept',
            origin TEXT NOT NULL DEFAULT 'recorded'
        );
CREATE UNIQUE INDEX IF NOT EXISTS chunks_path ON chunks(filePath);
CREATE INDEX IF NOT EXISTS chunks_day ON chunks(day, startMS);
CREATE INDEX IF NOT EXISTS chunks_audio ON chunks(audioState, startMS);
CREATE TABLE IF NOT EXISTS events (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            timeMS INTEGER NOT NULL,
            kind TEXT NOT NULL,
            message TEXT NOT NULL DEFAULT ''
        );
CREATE INDEX IF NOT EXISTS events_time ON events(timeMS);
CREATE TABLE IF NOT EXISTS transcripts (
            chunkID INTEGER PRIMARY KEY,
            state TEXT NOT NULL,
            engine TEXT NOT NULL DEFAULT '',
            error TEXT NOT NULL DEFAULT '',
            elapsedMS INTEGER NOT NULL DEFAULT 0,
            finishedMS INTEGER NOT NULL
        );
CREATE TABLE IF NOT EXISTS segments (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            chunkID INTEGER NOT NULL,
            startMS INTEGER NOT NULL,
            endMS INTEGER NOT NULL,
            day TEXT NOT NULL,
            text TEXT NOT NULL,
            speakerID TEXT,
            speakerLabel TEXT,
            mergedIntoID INTEGER,
            mergedSources TEXT,
            refinedText TEXT,
            refinedModel TEXT,
            translatedText TEXT
        );
CREATE INDEX IF NOT EXISTS segments_chunk ON segments(chunkID);
CREATE INDEX IF NOT EXISTS segments_day ON segments(day, startMS);
CREATE INDEX IF NOT EXISTS segments_start ON segments(startMS, id);
CREATE TABLE IF NOT EXISTS speakers (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            isSelf INTEGER NOT NULL DEFAULT 0,
            source TEXT NOT NULL DEFAULT 'manual',
            updatedMS INTEGER NOT NULL
        );
CREATE TABLE IF NOT EXISTS segment_voiceprints (
            segmentID INTEGER PRIMARY KEY,
            vector BLOB NOT NULL,
            speechMS INTEGER NOT NULL,
            model TEXT NOT NULL,
            rmsDB REAL
        );
CREATE TABLE IF NOT EXISTS speaker_samples (
            speakerID TEXT NOT NULL,
            segmentID INTEGER NOT NULL,
            negative INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (speakerID, segmentID)
        );
CREATE INDEX IF NOT EXISTS speaker_samples_segment ON speaker_samples(segmentID);
CREATE TABLE IF NOT EXISTS speaker_enrollments (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            speakerID TEXT NOT NULL,
            vector BLOB NOT NULL,
            speechMS INTEGER NOT NULL,
            model TEXT NOT NULL,
            createdMS INTEGER NOT NULL
        );
CREATE INDEX IF NOT EXISTS speaker_enrollments_speaker ON speaker_enrollments(speakerID);
CREATE TABLE IF NOT EXISTS notes (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            createdMS INTEGER NOT NULL,
            day TEXT NOT NULL,
            text TEXT NOT NULL,
            conversationStartMS INTEGER
        );
CREATE INDEX IF NOT EXISTS notes_day ON notes(day, createdMS);
CREATE TABLE IF NOT EXISTS conversation_summaries (
            day TEXT NOT NULL,
            conversationStartMS INTEGER NOT NULL,
            conversationEndMS INTEGER NOT NULL,
            title TEXT NOT NULL,
            summary TEXT NOT NULL,
            keyPointsJSON TEXT NOT NULL,
            actionItemsJSON TEXT NOT NULL,
            dismissedTasksJSON TEXT NOT NULL DEFAULT '[]',
            model TEXT NOT NULL,
            updatedMS INTEGER NOT NULL,
            PRIMARY KEY (day, conversationStartMS)
        );
"#;
const PROFILES: &str = "copilot.workspace_profiles.v1";
const TODOS: &str = "manual_todos";
const SEG: &str = "SELECT id, chunkID, startMS, endMS, day, text, speakerID, speakerLabel,
            speakerSource, speakerScore, refinedText, refinedModel, translatedText FROM
            segments WHERE mergedIntoID IS NULL";
const SUMMARY: &str = "SELECT day, conversationStartMS, conversationEndMS, title, summary,
            keyPointsJSON, actionItemsJSON, dismissedTasksJSON, model, updatedMS FROM
            conversation_summaries";
const CHUNK: &str = "SELECT id, startMS, durationMS, day, filePath, byteCount, deviceName,
            droppedFrames, audioState, origin FROM chunks";
fn sql(e: rusqlite::Error) -> EarpieceError {
    EarpieceError::Storage(e.to_string())
}
fn cap(limit: usize) -> i64 {
    limit.try_into().unwrap_or(i64::MAX)
}
fn rows<T>(
    db: &Connection,
    query: &str,
    args: impl Params,
    read: fn(&Row) -> rusqlite::Result<T>,
) -> Result<Vec<T>> {
    let mut st = db.prepare(query).map_err(sql)?;
    let iter = st.query_map(args, read).map_err(sql)?;
    iter.collect::<rusqlite::Result<_>>().map_err(sql)
}
fn chunk(r: &Row) -> rusqlite::Result<ChunkRecord> {
    Ok(ChunkRecord {
        id: r.get(0)?,
        start_ms: r.get(1)?,
        duration_ms: r.get(2)?,
        day: r.get(3)?,
        file_path: r.get(4)?,
        byte_count: r.get(5)?,
        device_name: r.get(6)?,
        dropped_frames: r.get(7)?,
        audio_state: r.get(8)?,
        origin: r.get(9)?,
    })
}
fn segment(r: &Row) -> rusqlite::Result<SegmentRecord> {
    Ok(SegmentRecord {
        id: r.get(0)?,
        chunk_id: r.get(1)?,
        start_ms: r.get(2)?,
        end_ms: r.get(3)?,
        day: r.get(4)?,
        text: r.get(5)?,
        speaker_id: r.get(6)?,
        speaker_label: r.get(7)?,
        speaker_source: r.get(8)?,
        speaker_score: r.get(9)?,
        refined_text: r.get(10)?,
        refined_model: r.get(11)?,
        translated_text: r.get(12)?,
    })
}
fn note(r: &Row) -> rusqlite::Result<NoteRecord> {
    Ok(NoteRecord {
        id: r.get(0)?,
        created_ms: r.get(1)?,
        day: r.get(2)?,
        text: r.get(3)?,
        conversation_start_ms: r.get(4)?,
    })
}
// Swift Codable retains capitalized acronyms. Keep the IPC representation unchanged.
fn keys(v: &mut Value, to_mac: bool) {
    match v {
        Value::Array(a) => {
            for item in a {
                keys(item, to_mac)
            }
        }
        Value::Object(obj) => {
            for (rust, mac) in [
                ("timeMs", "timeMS"),
                ("segmentId", "segmentID"),
                ("createdMs", "createdMS"),
                ("conversationStartMs", "conversationStartMS"),
                ("updatedMs", "updatedMS"),
                ("baseUrl", "baseURL"),
                ("inputDeviceId", "inputDeviceUID"),
                ("activeWorkspaceProfileId", "activeWorkspaceProfileID"),
            ] {
                let (a, b) = if to_mac { (rust, mac) } else { (mac, rust) };
                if let Some(x) = obj.remove(a) {
                    obj.insert(b.into(), x);
                }
            }
            for val in obj.values_mut() {
                keys(val, to_mac);
            }
        }
        _ => {}
    }
}
fn encode<T: Serialize + ?Sized>(item: &T) -> Result<String> {
    let mut v = serde_json::to_value(item)?;
    keys(&mut v, true);
    Ok(serde_json::to_string(&v)?)
}
fn decode<T: DeserializeOwned>(s: &str) -> serde_json::Result<T> {
    let mut v = serde_json::from_str(s)?;
    keys(&mut v, false);
    serde_json::from_value(v)
}
fn meta<T: DeserializeOwned + Default>(db: &Connection, key: &str) -> Result<T> {
    let raw: Option<String> = db
        .query_row("SELECT value FROM meta WHERE key=?", [key], |r| r.get(0))
        .optional()
        .map_err(sql)?;
    Ok(raw.as_deref().map(decode).transpose()?.unwrap_or_default())
}
fn save_meta<T: Serialize + ?Sized>(db: &Connection, key: &str, data: &T) -> Result<()> {
    db.execute(
        "INSERT INTO meta(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET
            value=excluded.value",
        params![key, encode(data)?],
    )
    .map_err(sql)?;
    Ok(())
}
fn json<T: DeserializeOwned>(r: &Row, i: usize) -> rusqlite::Result<T> {
    decode(&r.get::<_, String>(i)?).map_err(|e| {
        rusqlite::Error::FromSqlConversionFailure(i, rusqlite::types::Type::Text, Box::new(e))
    })
}
fn summary(r: &Row) -> rusqlite::Result<ConversationSummaryRecord> {
    Ok(ConversationSummaryRecord {
        day: r.get(0)?,
        conversation_start_ms: r.get(1)?,
        conversation_end_ms: r.get(2)?,
        title: r.get(3)?,
        summary: r.get(4)?,
        key_points: json(r, 5)?,
        action_items: json(r, 6)?,
        dismissed_action_tasks: json(r, 7)?,
        model: r.get(8)?,
        updated_ms: r.get(9)?,
    })
}
fn write_summary(db: &Connection, s: &ConversationSummaryRecord) -> Result<()> {
    db.execute(
        "INSERT INTO conversation_summaries(day, conversationStartMS,
            conversationEndMS, title, summary, keyPointsJSON, actionItemsJSON,
            dismissedTasksJSON, model, updatedMS) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(day, conversationStartMS) DO UPDATE SET
            conversationEndMS=excluded.conversationEndMS, title=excluded.title,
            summary=excluded.summary, keyPointsJSON=excluded.keyPointsJSON,
            actionItemsJSON=excluded.actionItemsJSON,
            dismissedTasksJSON=excluded.dismissedTasksJSON, model=excluded.model,
            updatedMS=excluded.updatedMS",
        params![
            s.day,
            s.conversation_start_ms,
            s.conversation_end_ms,
            s.title,
            s.summary,
            encode(&s.key_points)?,
            encode(&s.action_items)?,
            encode(&s.dismissed_action_tasks)?,
            s.model,
            s.updated_ms,
        ],
    )
    .map_err(sql)?;
    Ok(())
}
fn similar(a: &str, b: &str, same_segment: bool) -> bool {
    let normalize = |s: &str| {
        s.to_lowercase()
            .chars()
            .filter(|c| c.is_alphanumeric())
            .collect::<String>()
    };
    let (a, b) = (normalize(a), normalize(b));
    if a.is_empty() || b.is_empty() {
        return false;
    }
    if a == b
        || (a.chars().count().min(b.chars().count()) >= 4 && (a.contains(&b) || b.contains(&a)))
    {
        return true;
    }
    let pairs = |s: &str| s.chars().zip(s.chars().skip(1)).collect::<HashSet<_>>();
    let (x, y) = (pairs(&a), pairs(&b));
    x.intersection(&y).count() as f64 / x.union(&y).count().max(1) as f64
        >= if same_segment { 0.30 } else { 0.55 }
}
pub struct Store {
    history: Mutex<Option<History>>,
    db: Mutex<Connection>,
    base: Option<PathBuf>,
}
impl Store {
    pub fn open(path: &Path) -> Result<Self> {
        if let Some(p) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
            std::fs::create_dir_all(p)?;
        }
        Self::init(
            Connection::open(path).map_err(sql)?,
            path.canonicalize()?.parent().map(Path::to_owned),
        )
    }
    pub fn open_in_memory() -> Result<Self> {
        Self::init(Connection::open_in_memory().map_err(sql)?, None)
    }
    fn init(db: Connection, base: Option<PathBuf>) -> Result<Self> {
        db.busy_timeout(Duration::from_secs(5)).map_err(sql)?;
        db.pragma_update(None, "journal_mode", "WAL").map_err(sql)?;
        let store = Self {
            history: Mutex::new(None),
            db: Mutex::new(db),
            base,
        };
        store.transaction(|db| {
            db.execute_batch(SCHEMA).map_err(sql)?;
            for (table, fields) in [
                (
                    "segments",
                    &[
                        "speakerID TEXT",
                        "speakerLabel TEXT",
                        "speakerSource TEXT",
                        "speakerScore REAL",
                        "mergedIntoID INTEGER",
                        "mergedSources TEXT",
                        "refinedText TEXT",
                        "refinedModel TEXT",
                        "translatedText TEXT",
                    ][..],
                ),
                ("segment_voiceprints", &["rmsDB REAL"][..]),
                (
                    "conversation_summaries",
                    &["dismissedTasksJSON TEXT NOT NULL DEFAULT '[]'"][..],
                ),
            ] {
                let names = rows(db, &format!("PRAGMA table_info({table})"), [], |r| {
                    r.get::<_, String>(1)
                })?;
                for field in fields {
                    if !names
                        .iter()
                        .any(|n| n.eq_ignore_ascii_case(field.split_whitespace().next().unwrap()))
                    {
                        db.execute_batch(&format!("ALTER TABLE {table} ADD COLUMN {field}"))
                            .map_err(sql)?;
                    }
                }
            }
            db.execute_batch("CREATE INDEX IF NOT EXISTS segments_merged ON segments(mergedIntoID)")
                .map_err(sql)
        })?;
        Ok(store)
    }
    fn transaction<T>(&self, f: impl FnOnce(&Connection) -> Result<T>) -> Result<T> {
        let mut db = self.db.lock();
        let tx = db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(sql)?;
        let value = f(&tx)?;
        tx.commit().map_err(sql)?;
        Ok(value)
    }
    fn execute(&self, q: &str, args: impl Params) -> Result<()> {
        self.db.lock().execute(q, args).map_err(sql)?;
        Ok(())
    }
    pub fn load_settings(&self) -> AppSettings {
        // Keep the rest of the app usable if settings cannot be read. This
        // fallback cannot start recording or purge audio, even at startup.
        self.try_load_settings().unwrap_or_else(|_| AppSettings {
            start_recording_at_launch: false,
            delete_silent_audio: false,
            retention_days: 0,
            pause_on_screen_lock: true,
            system_audio_mode: SystemAudioMode::Off,
            recording_schedule: RecordingSchedule {
                enabled: true,
                weekdays: Default::default(),
                ..Default::default()
            },
            ..Default::default()
        })
    }

    pub fn try_load_settings(&self) -> Result<AppSettings> {
        let raw: Option<String> = self
            .db
            .lock()
            .query_row("SELECT value FROM meta WHERE key='settings'", [], |r| {
                r.get(0)
            })
            .optional()
            .map_err(sql)?;
        let Some(raw) = raw else {
            return Ok(AppSettings::default());
        };
        let mut v: Value = decode(&raw)?;
        if v.as_object().is_none_or(|fields| fields.is_empty()) {
            return Err(EarpieceError::Storage("录音设置不是有效对象".into()));
        }
        if let Some(schedule) = v.get("recordingSchedule") {
            // Serde defaults are useful for older unrelated settings, but a
            // partial schedule must never silently become a wider window.
            let enabled = schedule.get("enabled").and_then(Value::as_bool);
            if enabled.is_none()
                || (enabled == Some(true)
                    && ["weekdays", "startMinutes", "endMinutes"]
                        .iter()
                        .any(|key| schedule.get(*key).is_none()))
            {
                return Err(EarpieceError::Storage("录音时间设置不完整".into()));
            }
        }
        if v.get("retention").is_some() {
            v["retentionDays"] = v
                .pointer("/retention/days")
                .filter(|d| d.is_number())
                .cloned()
                .unwrap_or(Value::from(0));
        }
        let mut result = AppSettings::default();
        if let Some(fields) = v.as_object() {
            for (key, value) in fields {
                let mut next = serde_json::to_value(&result).unwrap_or_default();
                next[key] = value.clone();
                match serde_json::from_value(next) {
                    Ok(s) => result = s,
                    // Preserve compatibility with unrelated newer Mac fields.
                    Err(e)
                        if matches!(
                            key.as_str(),
                            "startRecordingAtLaunch"
                                | "recordingMode"
                                | "recordingSchedule"
                                | "pauseOnScreenLock"
                                | "inputDeviceId"
                                | "muteMicListenOnly"
                                | "systemAudioMode"
                                | "deleteSilentAudio"
                                | "chunkSeconds"
                                | "retentionDays"
                        ) =>
                    {
                        return Err(e.into())
                    }
                    Err(_) => (),
                }
            }
        }
        // Chinese-only meetings did not run translation before the separate switch.
        if result.peer_language_mode == PeerLanguageMode::Chinese {
            result.auto_translate_enabled = false;
        }
        Ok(result)
    }
    pub fn save_settings(&self, s: &AppSettings) -> Result<()> {
        self.transaction(|db| {
            let mut old: Value = meta(db, "settings")?;
            let mut new = serde_json::to_value(s)?;
            new["retention"] =
                serde_json::json!({"days":(s.retention_days>0).then_some(s.retention_days)});
            fn merge(old: &mut Value, new: Value) {
                if let (Some(dest), Some(src)) = (old.as_object_mut(), new.as_object()) {
                    for (k, v) in src {
                        merge(dest.entry(k).or_insert(Value::Null), v.clone());
                    }
                } else {
                    *old = new;
                }
            }
            merge(&mut old, new);
            save_meta(db, "settings", &old)
        })
    }
    pub fn load_profiles(&self) -> Result<Vec<CopilotWorkspaceProfile>> {
        meta(&self.db.lock(), PROFILES)
    }
    pub fn save_profiles(&self, profiles: &[CopilotWorkspaceProfile]) -> Result<()> {
        save_meta(&self.db.lock(), PROFILES, profiles)
    }
    pub fn list_manual_todos(&self) -> Result<Vec<ManualTodoRecord>> {
        meta(&self.db.lock(), TODOS)
    }
    pub fn save_manual_todos(&self, todos: &[ManualTodoRecord]) -> Result<()> {
        save_meta(&self.db.lock(), TODOS, todos)
    }
    pub fn insert_chunk(&self, c: &ChunkRecord) -> Result<i64> {
        let db = self.db.lock();
        db.execute(
            "INSERT INTO chunks(startMS, durationMS, day, filePath, byteCount,
            deviceName, droppedFrames, audioState, origin) VALUES(?, ?, ?, ?, ?, ?, ?,
            ?, ?)",
            params![
                c.start_ms,
                c.duration_ms,
                c.day,
                c.file_path,
                c.byte_count,
                c.device_name,
                c.dropped_frames,
                c.audio_state,
                c.origin,
            ],
        )
        .map_err(sql)?;
        Ok(db.last_insert_rowid())
    }
    pub fn chunk(&self, id: i64) -> Result<Option<ChunkRecord>> {
        self.db
            .lock()
            .query_row(&format!("{CHUNK} WHERE id=?"), [id], chunk)
            .optional()
            .map_err(sql)
    }
    pub fn chunks_on_day(&self, day: &str) -> Result<Vec<ChunkRecord>> {
        rows(
            &self.db.lock(),
            &format!("{CHUNK} WHERE day=? ORDER BY startMS,id"),
            [day],
            chunk,
        )
    }
    pub fn audio_only_on_day(&self, day: &str) -> Result<Vec<AudioOnlyRecord>> {
        rows(
            &self.db.lock(),
            "SELECT c.id, c.startMS, c.durationMS, coalesce(t.state='failed',0)
             FROM chunks c LEFT JOIN transcripts t ON t.chunkID=c.id
             WHERE c.day=? AND c.audioState='kept'
             AND NOT EXISTS(SELECT 1 FROM segments s WHERE s.chunkID=c.id)
             ORDER BY c.startMS DESC, c.id DESC",
            [day],
            |r| {
                Ok(AudioOnlyRecord {
                    chunk_id: r.get(0)?,
                    start_ms: r.get(1)?,
                    duration_ms: r.get(2)?,
                    failed: r.get(3)?,
                })
            },
        )
    }

    pub fn mark_chunk_audio_state(&self, id: i64, state: &str) -> Result<()> {
        self.execute(
            "UPDATE chunks SET audioState=? WHERE id=?",
            params![state, id],
        )
    }
    pub fn record_event(&self, kind: &str, message: &str) -> Result<()> {
        self.execute(
            "INSERT INTO events(timeMS,kind,message) VALUES(?,?,?)",
            params![now_ms(), kind, message],
        )
    }
    pub fn upsert_transcript_state(
        &self,
        chunk_id: i64,
        state: &str,
        engine: &str,
        error: &str,
        elapsed_ms: i64,
    ) -> Result<()> {
        self.execute(
            "INSERT INTO transcripts(chunkID, state, engine, error, elapsedMS,
            finishedMS) VALUES(?, ?, ?, ?, ?, ?) ON CONFLICT(chunkID) DO UPDATE SET
            state=excluded.state, engine=excluded.engine, error=excluded.error,
            elapsedMS=excluded.elapsedMS, finishedMS=excluded.finishedMS",
            params![chunk_id, state, engine, error, elapsed_ms, now_ms()],
        )
    }
    pub fn insert_segments(&self, chunk_id: i64, segments: &[SegmentRecord]) -> Result<Vec<i64>> {
        self.transaction(|db| Self::insert_rows(db, chunk_id, segments))
    }

    /// A second window may have completed the same retry while ASR was running.
    pub fn finish_retry(
        &self,
        chunk_id: i64,
        segments: &[SegmentRecord],
        failed: bool,
        elapsed_ms: i64,
    ) -> Result<()> {
        self.transaction(|db| {
            let eligible: bool = db.query_row(
                "SELECT EXISTS(SELECT 1 FROM chunks c WHERE c.id=? AND c.audioState='kept'
                 AND NOT EXISTS(SELECT 1 FROM segments s WHERE s.chunkID=c.id))",
                [chunk_id], |r|r.get(0)).map_err(sql)?;
            if !eligible {
                return Err(EarpieceError::InvalidArgument("录音已清理或已有转写".into()));
            }
            Self::insert_rows(db, chunk_id, segments)?;
            let status = if failed { "failed" } else if segments.is_empty() { "empty" } else { "done" };
            db.execute("INSERT OR REPLACE INTO transcripts(chunkID,state,engine,error,elapsedMS,finishedMS)
                VALUES(?,?,'sensevoice','',?,?)",params![chunk_id,status,elapsed_ms,now_ms()]).map_err(sql)?;
            Ok(())
        })
    }

    fn insert_rows(db: &Connection, chunk_id: i64, segments: &[SegmentRecord]) -> Result<Vec<i64>> {
        let mut stmt = db
            .prepare(
                "INSERT INTO segments(chunkID, startMS, endMS, day, text, speakerID,
            speakerLabel, speakerSource, speakerScore, refinedText, refinedModel,
            translatedText) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            )
            .map_err(sql)?;
        segments
            .iter()
            .map(|s| {
                let values = params![
                    chunk_id,
                    s.start_ms,
                    s.end_ms,
                    s.day,
                    s.text,
                    s.speaker_id,
                    s.speaker_label,
                    s.speaker_source,
                    s.speaker_score,
                    s.refined_text,
                    s.refined_model,
                    s.translated_text,
                ];
                stmt.insert(values).map_err(sql)
            })
            .collect()
    }
    pub fn segments_on_day(&self, day: &str) -> Result<Vec<SegmentRecord>> {
        rows(
            &self.db.lock(),
            &format!("{SEG} AND day=? ORDER BY startMS,id"),
            [day],
            segment,
        )
    }
    pub fn recent_segments(&self, limit: usize) -> Result<Vec<SegmentRecord>> {
        let mut items = rows(
            &self.db.lock(),
            &format!("{SEG} ORDER BY startMS DESC,id DESC LIMIT ?"),
            [cap(limit)],
            segment,
        )?;
        items.reverse();
        Ok(items)
    }
    pub fn update_segment_speaker(
        &self,
        segment_id: i64,
        speaker_id: Option<&str>,
        speaker_label: Option<&str>,
        source: &str,
        score: Option<f64>,
    ) -> Result<()> {
        self.execute(
            "UPDATE segments SET speakerID=?, speakerLabel=?, speakerSource=?,
            speakerScore=? WHERE id=?",
            params![speaker_id, speaker_label, source, score, segment_id],
        )
    }
    pub fn update_segment_translation(&self, segment_id: i64, translated: &str) -> Result<()> {
        self.execute(
            "UPDATE segments SET translatedText=? WHERE id=?",
            params![translated, segment_id],
        )
    }
    pub fn update_segment_refined(
        &self,
        segment_id: i64,
        refined: &str,
        model: &str,
    ) -> Result<()> {
        self.execute(
            "UPDATE segments SET refinedText=?,refinedModel=? WHERE id=?",
            params![refined, model, segment_id],
        )
    }
    pub fn day_summaries(&self, limit: usize) -> Result<Vec<DaySummary>> {
        rows(
            &self.db.lock(),
            "WITH days AS (SELECT day FROM chunks UNION SELECT day FROM segments ORDER BY
            day DESC LIMIT ?) SELECT day, sum(seg), sum(1-seg), min(startMS), max(endMS)
            FROM ( SELECT day, startMS, startMS+durationMS AS endMS, 0 AS seg FROM
            chunks JOIN days USING(day) UNION ALL SELECT day, startMS, endMS, 1 FROM
            segments JOIN days USING(day) WHERE mergedIntoID IS NULL) GROUP BY day ORDER
            BY day DESC",
            [cap(limit)],
            |r| {
                Ok(DaySummary {
                    day: r.get(0)?,
                    segment_count: r.get(1)?,
                    chunk_count: r.get(2)?,
                    first_ms: r.get(3)?,
                    last_ms: r.get(4)?,
                })
            },
        )
    }
    pub fn speakers(&self) -> Result<Vec<SpeakerRecord>> {
        rows(
            &self.db.lock(),
            "SELECT id, name, isSelf, source, updatedMS FROM speakers ORDER BY isSelf
            DESC, updatedMS DESC, id",
            [],
            |r| {
                Ok(SpeakerRecord {
                    id: r.get(0)?,
                    name: r.get(1)?,
                    is_self: r.get(2)?,
                    source: r.get(3)?,
                    updated_ms: r.get(4)?,
                })
            },
        )
    }
    pub fn upsert_speaker(&self, s: &SpeakerRecord) -> Result<()> {
        self.execute(
            "INSERT INTO speakers(id, name, isSelf, source, updatedMS) VALUES(?, ?, ?, ?,
            ?) ON CONFLICT(id) DO UPDATE SET name=excluded.name, isSelf=excluded.isSelf,
            source=excluded.source, updatedMS=excluded.updatedMS",
            params![s.id, s.name, s.is_self, s.source, s.updated_ms],
        )
    }
    pub fn save_enrollment(
        &self,
        speaker_id: &str,
        vector: &[f32],
        speech_ms: i64,
        model: &str,
    ) -> Result<i64> {
        if vector.is_empty() || vector.iter().any(|x| !x.is_finite()) {
            return Err(EarpieceError::InvalidArgument("无效声纹".into()));
        }
        let blob: Vec<u8> = vector.iter().flat_map(|v| v.to_le_bytes()).collect();
        let db = self.db.lock();
        db.execute(
            "INSERT INTO speaker_enrollments(speakerID, vector, speechMS, model,
            createdMS) VALUES(?, ?, ?, ?, ?)",
            params![speaker_id, blob, speech_ms, model, now_ms()],
        )
        .map_err(sql)?;
        Ok(db.last_insert_rowid())
    }
    pub fn enrollments(&self, speaker_id: Option<&str>) -> Result<Vec<(String, Vec<f32>, i64)>> {
        rows(
            &self.db.lock(),
            "SELECT speakerID, vector, speechMS FROM speaker_enrollments WHERE ?1 IS NULL
            OR speakerID=?1 ORDER BY id",
            [speaker_id],
            |r| {
                let b: Vec<u8> = r.get(1)?;
                let (floats, tail) = b.as_chunks::<4>();
                if !tail.is_empty() {
                    return Err(rusqlite::Error::FromSqlConversionFailure(
                        1,
                        rusqlite::types::Type::Blob,
                        "声纹数据长度不是 4 的倍数".into(),
                    ));
                }
                Ok((
                    r.get(0)?,
                    floats.iter().copied().map(f32::from_le_bytes).collect(),
                    r.get(2)?,
                ))
            },
        )
    }
    pub fn has_self_enrollment(&self) -> Result<bool> {
        self.db
            .lock()
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM speaker_enrollments e LEFT JOIN speakers s ON
            e.speakerID=s.id WHERE (s.isSelf=1 OR e.speakerID IN ('spk_self', 'self'))
            AND length(e.vector)>0)",
                [],
                |r| r.get(0),
            )
            .map_err(sql)
    }
    pub fn add_note(
        &self,
        day: &str,
        text: &str,
        conversation_start_ms: Option<i64>,
    ) -> Result<NoteRecord> {
        let created_ms = now_ms();
        let db = self.db.lock();
        db.execute(
            "INSERT INTO notes(createdMS,day,text,conversationStartMS) VALUES(?,?,?,?)",
            params![created_ms, day, text, conversation_start_ms],
        )
        .map_err(sql)?;
        Ok(NoteRecord {
            id: db.last_insert_rowid(),
            created_ms,
            day: day.into(),
            text: text.into(),
            conversation_start_ms,
        })
    }
    pub fn notes_on_day(&self, day: &str) -> Result<Vec<NoteRecord>> {
        rows(
            &self.db.lock(),
            "SELECT id, createdMS, day, text, conversationStartMS FROM notes WHERE day=?
            ORDER BY createdMS, id",
            [day],
            note,
        )
    }
    pub fn delete_note(&self, id: i64) -> Result<()> {
        self.execute("DELETE FROM notes WHERE id=?", [id])
    }
    pub fn delete_summary(&self, day: &str, conversation_start_ms: i64) -> Result<bool> {
        let db = self.db.lock();
        let affected = db
            .execute(
                "DELETE FROM conversation_summaries WHERE day=? AND conversationStartMS=?",
                params![day, conversation_start_ms],
            )
            .map_err(sql)?;
        Ok(affected > 0)
    }
    pub fn save_summary(&self, summary_record: &ConversationSummaryRecord) -> Result<()> {
        self.transaction(|db| {
            let mut s = summary_record.clone();
            let prev = db
                .query_row(
                    &format!("{SUMMARY} WHERE day=? AND conversationStartMS=?"),
                    params![s.day, s.conversation_start_ms],
                    summary,
                )
                .optional()
                .map_err(sql)?;
            let mut done = vec![];
            if let Some(old) = prev {
                for task in old.dismissed_action_tasks {
                    if !s.dismissed_action_tasks.contains(&task) {
                        s.dismissed_action_tasks.push(task);
                    }
                }
                done.extend(old.action_items.into_iter().filter(|a| a.is_done));
            }
            s.action_items.retain_mut(|a| {
                if s.dismissed_action_tasks
                    .iter()
                    .any(|t| similar(t, &a.task, false))
                {
                    return false;
                }
                if let Some(i) = done.iter().position(|d| {
                    d.id == a.id
                        || similar(
                            &d.task,
                            &a.task,
                            d.segment_id.is_some() && d.segment_id == a.segment_id,
                        )
                }) {
                    a.id = done.remove(i).id;
                    a.is_done = true;
                }
                true
            });
            write_summary(db, &s)
        })
    }
    pub fn summaries_on_day(&self, day: &str) -> Result<Vec<ConversationSummaryRecord>> {
        rows(
            &self.db.lock(),
            &format!("{SUMMARY} WHERE day=? ORDER BY conversationStartMS"),
            [day],
            summary,
        )
    }
    pub fn all_summaries(&self, limit: usize) -> Result<Vec<ConversationSummaryRecord>> {
        rows(
            &self.db.lock(),
            &format!("{SUMMARY} ORDER BY conversationStartMS DESC LIMIT ?"),
            [cap(limit)],
            summary,
        )
    }
    pub fn purge_expired_audio(&self, retention_days: u32, now_ms: i64) -> Result<usize> {
        if retention_days == 0 {
            return Ok(0);
        }
        let today = chrono::DateTime::from_timestamp_millis(now_ms)
            .ok_or_else(|| EarpieceError::InvalidArgument("时间无效".into()))?
            .with_timezone(&chrono::Local)
            .date_naive();
        let Some(first) = today.checked_sub_days(chrono::Days::new(u64::from(retention_days - 1)))
        else {
            return Ok(0);
        };
        let mut count = 0;
        let db = self.db.lock();
        let expired = rows(
            &db,
            &format!("{CHUNK} WHERE audioState='kept' AND day<?"),
            [first.to_string()],
            chunk,
        )?;
        for c in expired {
            // Imported databases can refer to unrelated local files. Only remove managed audio.
            let path = Path::new(&c.file_path);
            if path.try_exists()? {
                let Some(base) = &self.base else { continue };
                let resolved = path.canonicalize()?;
                if !resolved.starts_with(base.join("recordings"))
                    || !matches!(
                        resolved
                            .extension()
                            .and_then(|e| e.to_str())
                            .unwrap_or("")
                            .to_ascii_lowercase()
                            .as_str(),
                        "wav" | "m4a" | "caf" | "flac"
                    )
                    || path.is_symlink()
                {
                    continue;
                }
                std::fs::remove_file(path)?;
            }
            count += db
                .execute(
                    "UPDATE chunks SET audioState='expired' WHERE id=? AND audioState='kept'",
                    [c.id],
                )
                .map_err(sql)?;
        }
        Ok(count)
    }
    pub fn search_all(&self, query: &str, limit: usize) -> Result<Vec<GlobalSearchHit>> {
        use GlobalSearchHitKind::*;
        let terms: Vec<_> = query.split_whitespace().map(str::to_lowercase).collect();
        if limit == 0 || terms.is_empty() {
            return Ok(vec![]);
        }
        let matches = |s: &str| {
            let lower = s.to_lowercase();
            terms.iter().all(|t| lower.contains(t))
        };
        let mut hits = vec![];
        for s in self.all_summaries(usize::MAX)? {
            let body = format!("{} {}", s.summary, s.key_points.join(" "));
            if matches(&format!("{} {body}", s.title)) {
                hits.push(GlobalSearchHit {
                    id: format!("sum-{}-{}", s.day, s.conversation_start_ms),
                    kind: Summary,
                    day: s.day,
                    time_ms: s.conversation_start_ms,
                    conversation_start_ms: Some(s.conversation_start_ms),
                    segment: None,
                    speaker_id: None,
                    speaker_label: None,
                    title: s.title,
                    snippet: body,
                });
            }
        }
        for t in self.list_unified_todos(true, usize::MAX)? {
            if matches(&format!("{} {}", t.owner, t.task)) {
                hits.push(GlobalSearchHit {
                    id: format!("todo-{}-{}", t.source, t.id),
                    kind: Todo,
                    day: t.day,
                    time_ms: t.time_ms.or(t.conversation_start_ms).unwrap_or_default(),
                    conversation_start_ms: t.conversation_start_ms,
                    segment: None,
                    speaker_id: None,
                    speaker_label: None,
                    title: t.owner,
                    snippet: t.task,
                });
            }
        }
        let db = self.db.lock();
        for n in rows(
            &db,
            "SELECT id, createdMS, day, text, conversationStartMS FROM notes ORDER BY
            createdMS DESC",
            [],
            note,
        )? {
            if matches(&n.text) {
                hits.push(GlobalSearchHit {
                    id: format!("note-{}", n.id),
                    kind: Note,
                    day: n.day,
                    time_ms: n.created_ms,
                    conversation_start_ms: n.conversation_start_ms,
                    segment: None,
                    speaker_id: None,
                    speaker_label: None,
                    title: "速记".into(),
                    snippet: n.text,
                });
            }
        }
        let mut stmt = db
            .prepare(&format!("{SEG} ORDER BY startMS DESC,id DESC"))
            .map_err(sql)?;
        let mut found = 0;
        for item in stmt.query_map([], segment).map_err(sql)? {
            let s = item.map_err(sql)?;
            let label = s.speaker_label.as_deref().unwrap_or_default();
            let translation = s.translated_text.as_deref().unwrap_or_default();
            if matches(&format!(
                "{label} {} {} {translation}",
                s.text,
                s.display_text()
            )) {
                let snippet = if matches(translation) {
                    translation
                } else if matches(&s.text) {
                    &s.text
                } else {
                    s.display_text()
                };
                hits.push(GlobalSearchHit {
                    id: format!("seg-{}", s.id),
                    kind: Segment,
                    day: s.day.clone(),
                    time_ms: s.start_ms,
                    conversation_start_ms: None,
                    speaker_id: s.speaker_id.clone(),
                    speaker_label: s.speaker_label.clone(),
                    title: label.into(),
                    snippet: snippet.into(),
                    segment: Some(s),
                });
                found += 1;
                if found == limit {
                    break;
                }
            }
        }
        hits.sort_by_key(|h| std::cmp::Reverse(h.time_ms));
        hits.truncate(limit);
        Ok(hits)
    }
    fn change_todo(&self, id: &str, source: &str, done: Option<bool>) -> Result<bool> {
        self.transaction(|db| match source {
            "manual" => {
                let mut todos: Vec<ManualTodoRecord> = meta(db, TODOS)?;
                let Some(i) = todos.iter().position(|t| t.id == id) else {
                    return Ok(false);
                };
                if let Some(b) = done {
                    todos[i].is_done = b;
                } else {
                    todos.remove(i);
                }
                save_meta(db, TODOS, &todos)?;
                Ok(true)
            }
            "ai" => {
                for mut s in rows(
                    db,
                    &format!("{SUMMARY} WHERE instr(actionItemsJSON,?)>0"),
                    [id],
                    summary,
                )? {
                    if let Some(i) = s.action_items.iter().position(|t| t.id == id) {
                        if let Some(b) = done {
                            s.action_items[i].is_done = b;
                        } else {
                            let task = s.action_items.remove(i).task;
                            if !s.dismissed_action_tasks.contains(&task) {
                                s.dismissed_action_tasks.push(task);
                            }
                        }
                        s.updated_ms = now_ms();
                        write_summary(db, &s)?;
                        return Ok(true);
                    }
                }
                Ok(false)
            }
            _ => Err(EarpieceError::InvalidArgument("未知待办来源".into())),
        })
    }
}
pub(crate) fn pinned(keys: &[String], day: &str, start: i64) -> bool {
    if keys.is_empty() {
        return false;
    }
    let id = start.to_string();
    keys.iter().any(|k| {
        k == &id
            || k.split_once(['#', '|', ':'])
                .is_some_and(|(d, s)| d == day && s == id)
            || k == &format!("sum-{day}-{id}")
    })
}
impl MeetingStoreProvider for Store {
    fn list_unified_todos(&self, include_done: bool, limit: usize) -> Result<Vec<UnifiedTodoItem>> {
        let mut items: Vec<_> = self
            .list_manual_todos()?
            .into_iter()
            .map(|m| UnifiedTodoItem {
                id: m.id,
                source: "manual".into(),
                owner: m.owner,
                task: m.task,
                day: m.day,
                is_done: m.is_done,
                time_ms: Some(m.created_ms),
                segment_id: None,
                conversation_start_ms: m.conversation_start_ms,
                source_title: m.source_title,
            })
            .collect();
        for s in self.all_summaries(usize::MAX)? {
            for a in s.action_items {
                items.push(UnifiedTodoItem {
                    id: a.id,
                    source: "ai".into(),
                    owner: a.owner,
                    task: a.task,
                    day: s.day.clone(),
                    is_done: a.is_done,
                    time_ms: a.time_ms,
                    segment_id: a.segment_id,
                    conversation_start_ms: Some(s.conversation_start_ms),
                    source_title: Some(s.title.clone()),
                });
            }
        }
        items.retain(|t| include_done || !t.is_done);
        items.sort_by_key(|t| {
            (
                t.is_done,
                std::cmp::Reverse(t.time_ms.or(t.conversation_start_ms)),
            )
        });
        items.truncate(limit);
        Ok(items)
    }
    fn add_manual_todo(&self, todo: ManualTodoRecord) -> Result<ManualTodoRecord> {
        self.transaction(|db| {
            let mut items: Vec<ManualTodoRecord> = meta(db, TODOS)?;
            if todo.task.trim().is_empty() || items.iter().any(|t| t.id == todo.id) {
                return Err(EarpieceError::InvalidArgument("待办为空或 ID 重复".into()));
            }
            items.push(todo.clone());
            save_meta(db, TODOS, &items)?;
            Ok(todo)
        })
    }
    fn toggle_todo(&self, id: &str, source: &str, is_done: bool) -> Result<bool> {
        self.change_todo(id, source, Some(is_done))
    }
    fn delete_todo(&self, id: &str, source: &str) -> Result<bool> {
        self.change_todo(id, source, None)
    }
    fn read_meeting_transcript(
        &self,
        day: &str,
        conversation_start_ms: Option<i64>,
        max_chars: usize,
    ) -> Result<String> {
        let seg = self.segments_on_day(day)?;
        let selected = if let Some(start) = conversation_start_ms {
            let summaries = self.summaries_on_day(day)?;
            if let Some(s) = summaries.iter().find(|s| s.conversation_start_ms == start) {
                seg.into_iter()
                    .filter(|x| (start..=s.conversation_end_ms).contains(&x.start_ms))
                    .collect()
            } else {
                ConversationGrouper::group(&seg, &summaries, &[], &self.chunks_on_day(day)?)
                    .into_iter()
                    .find(|g| g.start_ms == start)
                    .ok_or_else(|| EarpieceError::NotFound("未找到该对话".into()))?
                    .segments
            }
        } else {
            seg
        };
        let mut out = String::new();
        let mut left = max_chars;
        for s in selected {
            let line = format!(
                "[{}] {}：{}\n",
                format_hhmmss(s.start_ms),
                s.speaker_label.as_deref().unwrap_or("发言人"),
                s.display_text()
            );
            let piece: String = line.chars().take(left).collect();
            left -= piece.chars().count();
            out.push_str(&piece);
            if left == 0 {
                break;
            }
        }
        Ok(out)
    }
    fn search_historical_meetings(
        &self,
        query: &str,
        pinned_meeting_keys: &[String],
        limit: usize,
    ) -> Result<Vec<HistoricalMeetingHit>> {
        if limit == 0 {
            return Ok(vec![]);
        }
        let tokens = FastSearchTokenizer::tokenize_query(query);
        if tokens.terms.is_empty() && pinned_meeting_keys.is_empty() {
            return Ok(vec![]);
        }
        let mut cache = self.history.lock();
        let db = self.db.lock();
        let version = (
            db.total_changes(),
            db.query_row("PRAGMA data_version", [], |r| r.get::<_, i64>(0))
                .map_err(sql)?,
        );
        let cutoff = day_key_from_ms(now_ms() - 90 * 86_400_000);
        if cache.as_ref().is_none_or(|h| {
            h.version != version || h.cutoff != cutoff || h.pins != pinned_meeting_keys
        }) {
            *cache = Some(History::build(&db, version, cutoff, pinned_meeting_keys)?);
        }
        drop(db);
        Ok(cache
            .as_ref()
            .unwrap()
            .search(&tokens.terms, pinned_meeting_keys, limit))
    }
}

#[derive(Default)]
struct History {
    version: (u64, i64),
    cutoff: String,
    pins: Vec<String>,
    docs: Vec<(HistoricalMeetingHit, usize)>,
    postings: std::collections::HashMap<String, Vec<(usize, usize, f64)>>,
    average: f64,
}
impl History {
    fn build(
        db: &Connection,
        version: (u64, i64),
        cutoff: String,
        pins: &[String],
    ) -> Result<Self> {
        use std::collections::BTreeMap;
        let mut by_day = BTreeMap::<String, Vec<SegmentRecord>>::new();
        let mut summaries = BTreeMap::<String, Vec<ConversationSummaryRecord>>::new();
        let mut h = Self {
            version,
            cutoff,
            pins: pins.to_owned(),
            ..Self::default()
        };
        let recent = rows(
            db,
            &format!("{SEG} AND day>=? ORDER BY startMS DESC,id DESC LIMIT 2500"),
            [&h.cutoff],
            segment,
        )?;
        for s in recent.into_iter().rev() {
            by_day.entry(s.day.clone()).or_default().push(s);
        }
        // Pinned meetings remain searchable outside the rolling speech window.
        let query = format!("{SUMMARY} WHERE day>=? OR ? ORDER BY conversationStartMS");
        for s in rows(db, &query, params![h.cutoff, !pins.is_empty()], summary)? {
            if s.day >= h.cutoff || pinned(pins, &s.day, s.conversation_start_ms) {
                summaries.entry(s.day.clone()).or_default().push(s);
            }
        }
        let mut length = 0;
        let mut add =
            |day: &str, start: i64, time: i64, title: &str, snippet: String, is_summary: bool| {
                let mut doc = FastSearchTokenizer::tokenize_for_index(&snippet);
                let heading = if is_summary {
                    FastSearchTokenizer::tokenize_for_index(title)
                } else {
                    Default::default()
                };
                doc.length += heading.length;
                for (t, n) in &heading.term_frequencies {
                    *doc.term_frequencies.entry(t.clone()).or_default() += n;
                }
                for (t, n) in doc.term_frequencies {
                    let weight = if heading.term_frequencies.contains_key(&t) {
                        3.
                    } else if is_summary {
                        2.
                    } else {
                        1.
                    };
                    h.postings
                        .entry(t)
                        .or_default()
                        .push((h.docs.len(), n, weight));
                }
                length += doc.length;
                h.docs.push((
                    HistoricalMeetingHit {
                        id: format!("{day}|{start}"),
                        day: day.into(),
                        conversation_start_ms: start,
                        time_ms: time,
                        title: title.into(),
                        snippet,
                        score: 0.,
                        citation: format!("{day} {} {title}", format_hhmmss(time)),
                    },
                    doc.length,
                ));
            };
        for s in summaries.values().flatten() {
            let body = std::iter::once(s.summary.clone())
                .chain(s.key_points.iter().cloned())
                .chain(
                    s.action_items
                        .iter()
                        .map(|a| format!("{} {}", a.owner, a.task)),
                )
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>()
                .join(" · ");
            add(
                &s.day,
                s.conversation_start_ms,
                s.conversation_start_ms,
                &s.title,
                body,
                true,
            );
        }
        for key in pins {
            let Some((day, start)) = key.split_once(['#', '|', ':']) else {
                continue;
            };
            let Ok(start) = start.parse::<i64>() else {
                continue;
            };
            if summaries
                .get(day)
                .is_some_and(|sums| sums.iter().any(|s| s.conversation_start_ms == start))
            {
                continue;
            }
            let excerpt = rows(
                db,
                &format!("{SEG} AND day=? AND startMS>=? ORDER BY startMS,id LIMIT 12"),
                params![day, start],
                segment,
            )?;
            if excerpt.first().is_none_or(|s| s.start_ms != start) {
                continue;
            }
            let mut end = start;
            let mut body = String::new();
            for s in excerpt {
                if s.start_ms.saturating_sub(end) >= 300_000
                    || (s.start_ms != start && pinned(pins, day, s.start_ms))
                {
                    break;
                }
                end = end.max(s.end_ms);
                body.push_str(s.display_text());
                body.push(' ');
            }
            add(day, start, start, "对话记录", body, true);
        }
        for (day, seg) in by_day {
            let sums = summaries.get(&day).map(Vec::as_slice).unwrap_or_default();
            let chunks = rows(db, &format!("{CHUNK} WHERE day=?"), [&day], chunk)?;
            for g in ConversationGrouper::group(&seg, sums, &[], &chunks) {
                let mut start = None;
                for s in g.segments {
                    let active = sums.iter().rev().find(|x| {
                        (x.conversation_start_ms..=x.conversation_end_ms).contains(&s.start_ms)
                    });
                    let (id, title) = if let Some(x) = active {
                        start = None;
                        (x.conversation_start_ms, x.title.as_str())
                    } else {
                        if pinned(pins, &day, s.start_ms) {
                            start = Some(s.start_ms);
                        }
                        (*start.get_or_insert(s.start_ms), "对话记录")
                    };
                    let text = format!(
                        "{} {} {}",
                        s.text,
                        s.refined_text.as_deref().unwrap_or_default(),
                        s.translated_text.as_deref().unwrap_or_default()
                    );
                    add(&day, id, s.start_ms, title, text.trim().into(), false);
                }
            }
        }
        h.average = length as f64 / h.docs.len().max(1) as f64;
        Ok(h)
    }
    fn search(&self, terms: &[String], pins: &[String], limit: usize) -> Vec<HistoricalMeetingHit> {
        use std::collections::HashMap;
        let mut scores = HashMap::<usize, f64>::new();
        for t in terms {
            if let Some(list) = self.postings.get(t) {
                for &(i, n, weight) in list {
                    *scores.entry(i).or_default() += FastSearchTokenizer::bm25(
                        n,
                        self.docs[i].1,
                        self.average,
                        self.docs.len(),
                        list.len(),
                    ) * weight
                        * if t.starts_with("u:") { 0.08 } else { 1. };
                }
            }
        }
        if !pins.is_empty() {
            for (i, (d, _)) in self.docs.iter().enumerate() {
                if pinned(pins, &d.day, d.conversation_start_ms) {
                    scores.entry(i).or_default();
                }
            }
        }
        let mut best = HashMap::<&str, (bool, f64, i64, usize)>::new();
        let now = now_ms();
        for (i, score) in scores {
            let d = &self.docs[i].0;
            let rank = (
                pinned(pins, &d.day, d.conversation_start_ms),
                score / (1. + now.saturating_sub(d.time_ms).max(0) as f64 / 86_400_000. * 0.04),
                d.time_ms,
                usize::MAX - i,
            );
            let slot = best.entry(&d.id).or_insert(rank);
            if rank > *slot {
                *slot = rank;
            }
        }
        let mut sorted: Vec<_> = best.into_values().collect();
        sorted.sort_unstable_by(|a, b| b.partial_cmp(a).unwrap());
        sorted
            .into_iter()
            .take(limit)
            .map(|(_, score, _, rev)| {
                let mut hit = self.docs[usize::MAX - rev].0.clone();
                hit.score = score;
                let lower = hit.snippet.to_lowercase();
                let pos = terms
                    .iter()
                    .filter(|t| !t.starts_with("u:"))
                    .find_map(|t| lower.find(t))
                    .unwrap_or(0);
                hit.snippet = hit
                    .snippet
                    .chars()
                    .skip(lower[..pos].chars().count().saturating_sub(100))
                    .take(400)
                    .collect();
                hit
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::fs;
    const DAY: &str = "2026-01-02";
    fn sentence(start: i64) -> SegmentRecord {
        serde_json::from_value(
            json!({"id":0,"chunkId":1,"startMs":start,"endMs":start+10,"day":DAY,"text":"原文"}),
        )
        .unwrap()
    }
    fn summary_record() -> ConversationSummaryRecord {
        serde_json::from_value(json!({"day":DAY,"conversationStartMs":12,"conversationEndMs":30,"title":"周会","summary":"缓存优化","model":"test","updatedMs":40,"keyPoints":["性能"],"actionItems":[{"id":"a","task":"补足测试","timeMs":23,"segmentId":1},{"id":"b","task":"通知客户"}]})).unwrap()
    }
    #[test]
    fn legacy_migration_is_repeatable() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("earpiece.sqlite3");
        let db = Connection::open(&path).map_err(sql)?;
        db.execute_batch("CREATE TABLE segments(id INTEGER PRIMARY KEY,chunkID INTEGER,startMS INTEGER,endMS INTEGER,day TEXT,text TEXT);
 INSERT INTO segments VALUES(1,3,12,24,'2026-01-02','旧数据');
 CREATE TABLE conversation_summaries(day TEXT,conversationStartMS INTEGER,conversationEndMS INTEGER,title TEXT,summary TEXT,keyPointsJSON TEXT,actionItemsJSON TEXT,model TEXT,updatedMS INTEGER,PRIMARY KEY(day,conversationStartMS));
 CREATE TABLE segment_voiceprints(segmentID INTEGER PRIMARY KEY,vector BLOB,speechMS INTEGER,model TEXT)").map_err(sql)?;
        drop(db);
        for _ in 0..2 {
            let store = Store::open(&path)?;
            assert_eq!(store.segments_on_day(DAY)?[0].text, "旧数据");
            store.save_summary(&summary_record())?;
            assert_eq!(store.all_summaries(1)?, vec![summary_record()]);
            let conn = store.db.lock();
            assert_eq!(
                conn.query_row("PRAGMA journal_mode", [], |r| r.get::<_, String>(0))
                    .unwrap(),
                "wal"
            );
            assert_eq!(
                conn.query_row("PRAGMA busy_timeout", [], |r| r.get::<_, i64>(0))
                    .unwrap(),
                5000
            );
            let json: String = conn
                .query_row(
                    "SELECT actionItemsJSON FROM conversation_summaries",
                    [],
                    |r| r.get(0),
                )
                .unwrap();
            assert!(json.contains("segmentID") && json.contains("timeMS"));
        }
        Ok(())
    }
    #[test]
    fn corrupt_recording_settings_never_enable_capture_or_cleanup() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let store = Store::open(&dir.path().join("test.sqlite3"))?;
        assert_eq!(store.try_load_settings()?, AppSettings::default());
        let check_paused = || {
            assert!(store.try_load_settings().is_err());
            let s = store.load_settings();
            assert!(s.recording_schedule.enabled && s.recording_schedule.weekdays.is_empty());
            assert!(!s.start_recording_at_launch && !s.delete_silent_audio);
            assert_eq!(s.retention_days, 0);
        };
        for raw in [
            "{",
            "null",
            "[]",
            "{}",
            r#"{"recordingSchedule":{}}"#,
            r#"{"recordingSchedule":{"enabled":true}}"#,
            r#"{"pauseOnScreenLock":"false"}"#,
            r#"{"recordingSchedule":{"weekdays":"全部"}}"#,
            r#"{"systemAudioMode":"typo"}"#,
        ] {
            store.execute("INSERT OR REPLACE INTO meta VALUES('settings',?)", [raw])?;
            check_paused();
        }
        store.execute("ALTER TABLE meta RENAME TO bad_meta", [])?;
        check_paused();
        Ok(())
    }

    #[test]
    fn automation_switches_persist_without_changing_other_meeting_choices() -> Result<()> {
        let store = Store::open_in_memory()?;
        let defaults = store.try_load_settings()?;
        assert!(defaults.auto_prompt_enabled && defaults.auto_translate_enabled);
        store.execute(
            "INSERT INTO meta VALUES('settings',?)",
            [r#"{"peerLanguageMode":"chinese","copilotEnabled":false}"#],
        )?;
        let mut s = store.try_load_settings()?;
        assert!(s.auto_prompt_enabled && !s.auto_translate_enabled);
        s.set_copilot_automation(Some(false), Some(true));
        assert_eq!(s.peer_language_mode, PeerLanguageMode::BilingualAuto);
        assert!(!s.copilot_enabled && !s.should_translate());
        s.llm.enabled = true;
        assert!(!s.should_translate());
        s.copilot_enabled = true;
        assert!(s.should_translate() && !s.auto_prompt_enabled);
        s.set_peer_language_mode(PeerLanguageMode::English);
        s.set_copilot_automation(None, Some(false));
        assert_eq!(s.peer_language_mode, PeerLanguageMode::English);
        assert!(!s.should_translate());
        store.save_settings(&s)?;
        assert_eq!(store.try_load_settings()?, s);
        let fields = meta::<Value>(&store.db.lock(), "settings")?;
        assert_eq!(fields["autoPromptEnabled"], false);
        assert_eq!(fields["autoTranslateEnabled"], false);
        s.set_copilot_automation(Some(true), None);
        assert!(s.auto_prompt_enabled && !s.should_translate());
        s.set_peer_language_mode(PeerLanguageMode::BilingualAuto);
        assert!(s.should_translate());
        s.set_peer_language_mode(PeerLanguageMode::Chinese);
        assert!(!s.should_translate() && !s.auto_translate_enabled);
        s.set_peer_language_mode(PeerLanguageMode::English);
        assert!(s.should_translate());
        s.llm.enabled = false;
        assert!(!s.should_translate());
        Ok(())
    }

    #[test]
    fn metadata_and_enrollments() -> Result<()> {
        let s = Store::open_in_memory()?;
        s.execute(
            "INSERT INTO meta VALUES('settings',?)",
            [r#"{"retention":{},"startAtLogin":true,"asrBackend":"future","macOnly":17}"#],
        )?;
        let mut settings = s.load_settings();
        assert_eq!(settings.retention_days, 0);
        assert!(settings.start_at_login);
        settings.retention_days = 17;
        settings.llm.base_url = "http://localhost".into();
        s.save_settings(&settings)?;
        assert_eq!(s.load_settings(), settings);
        assert_eq!(meta::<Value>(&s.db.lock(), "settings")?["macOnly"], 17);
        let p = CopilotWorkspaceProfile::new("业务");
        s.save_profiles(std::slice::from_ref(&p))?;
        assert_eq!(s.load_profiles()?, [p]);
        let me = SpeakerRecord {
            id: "me".into(),
            name: "我".into(),
            is_self: true,
            source: "manual".into(),
            updated_ms: 20,
        };
        s.upsert_speaker(&me)?;
        assert_eq!(s.speakers()?, [me]);
        assert!(!s.has_self_enrollment()?);
        let v = vec![0.5, -0.25];
        s.save_enrollment("me", &v, 5000, "cam")?;
        assert_eq!(s.enrollments(Some("me"))?, [("me".into(), v, 5000)]);
        assert!(s.has_self_enrollment()?);
        Ok(())
    }
    #[test]
    fn resummarizing_preserves_user_choices() -> Result<()> {
        let s = Store::open_in_memory()?;
        let mut x = summary_record();
        s.save_summary(&x)?;
        assert!(s.toggle_todo("a", "ai", true)?);
        assert!(s.delete_todo("b", "ai")?);
        x.action_items[0].id = "new".into();
        x.action_items[0].task = "补足测试。".into();
        s.save_summary(&x)?;
        let updated = s.summaries_on_day(DAY)?.remove(0);
        assert_eq!(updated.dismissed_action_tasks, ["通知客户"]);
        assert_eq!(updated.action_items.len(), 1);
        assert!(updated.action_items[0].is_done);
        assert_eq!(updated.action_items[0].id, "a");
        assert!(s.list_unified_todos(false, 10)?.is_empty());
        assert!(s.toggle_todo("a", "ai", false)?);
        let m = s.add_manual_todo(serde_json::from_value(
            json!({"task":"整理纪要","day":DAY,"conversationStartMs":12}),
        )?)?;
        assert_eq!(s.list_manual_todos()?, std::slice::from_ref(&m));
        assert!(s.toggle_todo(&m.id, "manual", true)?);
        assert_eq!(s.list_unified_todos(true, 10)?.len(), 2);
        assert!(s.delete_todo(&m.id, "manual")?);
        Ok(())
    }
    #[test]
    fn transcript_search_cache_and_merged_segments() -> Result<()> {
        let s = Store::open_in_memory()?;
        let day = today_day_key();
        let day = day.as_str();
        let mut data = [sentence(12), sentence(500000)];
        for x in &mut data {
            x.day = day.into();
        }
        let ids = s.insert_segments(1, &data)?;
        s.upsert_transcript_state(1, "done", "asr", "", 42)?;
        s.update_segment_speaker(ids[0], Some("me"), Some("本人"), "auto", Some(0.95))?;
        s.update_segment_translation(ids[0], "hello")?;
        s.update_segment_refined(ids[0], "优化缓存", "model")?;
        assert_eq!(s.recent_segments(1)?[0].id, ids[1]);
        assert_eq!(s.day_summaries(1)?[0].segment_count, 2);
        let mut summary = summary_record();
        summary.day = day.into();
        s.save_summary(&summary)?;
        assert_eq!(s.search_historical_meetings("hello", &[], 5)?.len(), 1);
        assert_eq!(s.search_historical_meetings("缓存", &[], 5)?.len(), 1);
        assert_eq!(
            s.search_historical_meetings("", &[format!("{day}#500000")], 1)?[0]
                .conversation_start_ms,
            500000
        );
        assert!(s
            .read_meeting_transcript(day, Some(12), 100)?
            .contains("本人：优化缓存"));
        let n = s.add_note(day, "缓存", Some(12))?;
        assert_eq!(s.notes_on_day(day)?, std::slice::from_ref(&n));
        assert_eq!(s.search_all("缓存", 10)?.len(), 3);
        s.delete_note(n.id)?;
        assert_eq!(s.search_all("HELLO", 10)?.len(), 1);
        s.execute(
            "UPDATE segments SET mergedIntoID=? WHERE id=?",
            params![ids[0], ids[1]],
        )?;
        assert_eq!(s.recent_segments(10)?.len(), 1);
        assert!(s
            .search_historical_meetings("", &[format!("{day}#500000")], 1)?
            .is_empty());
        Ok(())
    }
    #[test]
    fn grouping_boundaries_and_note_override() {
        let a = sentence(1);
        let b = sentence(300011);
        let mut c = sentence(300100);
        c.chunk_id = 2;
        c.speaker_label = Some("对方".into());
        let n = NoteRecord {
            id: 1,
            day: DAY.into(),
            created_ms: 3,
            text: "重点".into(),
            conversation_start_ms: Some(1),
        };
        let groups = ConversationGrouper::group(&[c, b, a], &[], &[n], &[]);
        assert_eq!(groups.len(), 3);
        assert!(!groups[0].is_noise_snippet);
        assert!(groups[1].is_noise_snippet);
        assert!(groups[2].is_dual_track_call);
    }
    #[test]
    fn retention_only_removes_managed_audio() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let s = Store::open(&dir.path().join("earpiece.sqlite3"))?;
        let managed = dir.path().join("recordings");
        fs::create_dir(&managed)?;
        let old = managed.join("old.wav");
        let outside = dir.path().join("other.wav");
        for path in [&old, &outside] {
            fs::write(path, "audio")?;
            s.insert_chunk(&ChunkRecord {
                id: 0,
                start_ms: 0,
                duration_ms: 3,
                byte_count: 5,
                day: DAY.into(),
                device_name: "mic".into(),
                file_path: path.to_string_lossy().into_owned(),
                audio_state: "kept".into(),
                origin: "recorded".into(),
                dropped_frames: 0,
            })?;
        }
        assert_eq!(s.chunks_on_day(DAY)?.len(), 2);
        assert_eq!(s.purge_expired_audio(0, 1800000000000)?, 0);
        assert_eq!(s.purge_expired_audio(7, 1800000000000)?, 1);
        assert_eq!(s.chunk(1)?.unwrap().audio_state, "expired");
        assert!(outside.exists() && !old.exists());
        Ok(())
    }
}
