use anyhow::{anyhow, Result};
use earpiece_copilot::{
    detect_mentions_me, HttpLlmTransport, LiveTranslationService, LlmClient, MeetingCopilotEngine,
};
use earpiece_storage::{GlossaryCorrector, Store, WorkspaceIndexer};
use earpiece_types::*;
use earpiece_win_audio::{
    labeled_segment, AudioFrameBatch, ChunkWriter, DualTrackCaptureConfig, LiveTranscriber,
    LiveUtteranceEvent, SealedChunk, SenseVoiceService, VoiceprintService, WasapiDualTrackRecorder,
    WindowsMeetingDetector,
};
use earpiece_win_platform::allowed_now;
use earpiece_win_platform::{AppPaths, CredentialStore};
use parking_lot::{Mutex, RwLock};
use std::{
    path::PathBuf,
    sync::{
        atomic::{AtomicI64, Ordering},
        mpsc, Arc,
    },
    thread,
    time::Duration,
};
use tauri::{AppHandle, Emitter, Manager};

pub fn emit<T: serde::Serialize + Clone>(app: &AppHandle, event: &str, value: T) {
    if let Err(e) = app.emit(event, value) {
        tracing::warn!("{event}: {e}")
    }
}

fn database_watcher(database: PathBuf) -> impl FnMut() -> bool {
    let wal = database.with_extension("sqlite3-wal");
    let snapshot = move || {
        [&database, &wal].map(|path| {
            let meta = path.metadata().ok()?;
            Some((meta.modified().ok()?, meta.len()))
        })
    };
    let mut previous = snapshot();
    move || {
        let current = snapshot();
        let changed = current != previous;
        previous = current;
        changed
    }
}

pub struct AppState {
    pub paths: AppPaths,
    pub store: Arc<Store>,
    pub indexer: Arc<WorkspaceIndexer>,
    pub copilot: Arc<MeetingCopilotEngine>,
    pub translator: Arc<LiveTranslationService>,
    pub credentials: CredentialStore,
    pub sensevoice: Arc<SenseVoiceService>,
    pub voiceprint: Arc<VoiceprintService>,
    recorder: Mutex<Option<WasapiDualTrackRecorder>>,
    detector: Mutex<Option<WindowsMeetingDetector>>,
    pub audio_state: Arc<RwLock<AudioLevelSnapshot>>,
    pub live_turns: Arc<RwLock<Vec<CopilotTurn>>>,
    live_snapshot_writer: Mutex<()>,
    pub stealth_status: Arc<RwLock<StealthWindowStatus>>,
    recording_started_at: Arc<RwLock<Option<i64>>>,
    pub changes: Mutex<()>,
    control: Mutex<Control>,
    transport: Arc<HttpLlmTransport>,
}

#[derive(Default)]
struct Control {
    // None follows meeting detection. A pause persists until the user resumes.
    requested: Option<bool>,
    worker: Option<thread::JoinHandle<Result<()>>>,
    active: Option<Capture>,
    shutdown: bool,
    meeting_start: Option<i64>,
}

impl Control {
    fn toggle(&mut self, mode: RecordingMode) {
        self.requested = match (self.requested, mode) {
            (Some(false), RecordingMode::MeetingsOnly) => None,
            (Some(false), RecordingMode::Continuous) => Some(true),
            _ => Some(false),
        };
    }
}

#[derive(Clone, PartialEq)]
struct Capture {
    mic: Option<String>,
    muted: bool,
    system: bool,
    pid: Option<u32>,
    seconds: u32,
}

fn aliases(s: &AppSettings) -> Vec<String> {
    s.user_name_aliases
        .split([',', '，', '、', ';', '；', '\n'])
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .map(String::from)
        .collect()
}

impl AppState {
    pub fn init(paths: AppPaths) -> Result<Self> {
        paths.ensure_all()?;
        let store = Arc::new(Store::open(&paths.database_path())?);
        let s = store.load_settings();
        store.purge_expired_audio(s.retention_days, now_ms())?;
        let indexer = Arc::new(WorkspaceIndexer::new());
        let transport = Arc::new(HttpLlmTransport::new());
        let state = Self {
            copilot: Arc::new(MeetingCopilotEngine::new(
                indexer.clone(),
                Some(store.clone()),
                transport.clone(),
            )),
            translator: Arc::new(LiveTranslationService::new(transport.clone())),
            credentials: CredentialStore::new(&paths.data_dir),
            sensevoice: Arc::new(SenseVoiceService::new(
                &paths.sensevoice_dir(),
                &paths.runtime_dir(),
            )),
            voiceprint: Arc::new(VoiceprintService::new(
                &paths.campplus_dir(),
                &paths.runtime_dir(),
            )),
            recorder: Mutex::default(),
            detector: Mutex::default(),
            live_turns: Arc::default(),
            live_snapshot_writer: Mutex::default(),
            recording_started_at: Arc::default(),
            stealth_status: Arc::new(RwLock::new(StealthWindowStatus {
                supported: false,
                active: false,
                platform_note: "尚未启用窗口捕获保护".into(),
            })),
            audio_state: Arc::new(RwLock::new(AudioLevelSnapshot {
                state: if s.recording_mode == RecordingMode::MeetingsOnly {
                    RecorderStateKind::ArmedForMeetings
                } else {
                    RecorderStateKind::Stopped
                },
                mic_level: 0.,
                system_level: 0.,
                elapsed_seconds: 0,
                active_meeting: None,
                is_muted_listen_only: s.mute_mic_listen_only,
            })),
            changes: Mutex::default(),
            control: Mutex::new(Control {
                requested: (s.recording_mode == RecordingMode::Continuous)
                    .then_some(s.start_recording_at_launch),
                ..Default::default()
            }),
            paths,
            store,
            indexer,
            transport,
        };
        state.configure(&s, true)?;
        state.persist_live_snapshot();
        Ok(state)
    }

    fn persist_live_snapshot(&self) {
        // Serialize writers before sampling so a late translation cannot overwrite a reset.
        let _writer = self.live_snapshot_writer.lock();
        let utterances: Vec<_> = self
            .live_turns
            .read()
            .iter()
            .map(|turn| {
                serde_json::json!({
                    "startMS": turn.start_ms,
                    "text": turn.text,
                    "isFinal": turn.is_final,
                    "speakerName": turn.speaker_name,
                    "track": turn.role,
                    "translatedText": turn.translated_text,
                })
            })
            .collect();
        let mut payload = serde_json::json!({ "updatedAtMS": now_ms() });
        payload["utterances"] = serde_json::Value::Array(utterances);
        let dir = &self.paths.data_dir;
        let tmp = dir.join(format!(".live-{}.tmp", uuid::Uuid::new_v4()));
        if let Err(error) = std::fs::write(&tmp, payload.to_string())
            .and_then(|()| std::fs::rename(&tmp, dir.join("live.json")))
        {
            let _ = std::fs::remove_file(&tmp);
            tracing::warn!("写入实时转写快照失败: {error}");
        }
    }

    fn clear_live_turns(&self) {
        self.live_turns.write().clear();
        self.persist_live_snapshot();
    }

    fn update_live_turn(&self, turn: &CopilotTurn) -> bool {
        let mut turns = self.live_turns.write();
        if let Some(t) = turns.iter_mut().find(|t| t.id == turn.id) {
            *t = turn.clone();
        } else {
            if turn.translated_text.is_some() {
                return false;
            }
            turns.push(turn.clone());
            if turns.len() > 100 {
                turns.remove(0);
            }
        }
        drop(turns);
        self.persist_live_snapshot();
        true
    }

    pub fn configure(&self, s: &AppSettings, reindex: bool) -> Result<()> {
        self.copilot
            .set_auto_prompt_enabled(s.copilot_enabled && s.auto_prompt_enabled);
        let profile = self
            .store
            .load_profiles()?
            .into_iter()
            .find(|p| Some(&p.id) == s.active_workspace_profile_id.as_ref());
        let key = self.credentials.load_api_key()?;
        if reindex {
            if let Some(p) = &profile {
                self.index(&self.indexer, p)?;
            } else {
                self.indexer.clear()
            }
        }
        self.copilot.configure(
            self.indexer.current_brief(),
            s.user_role_brief.clone(),
            s.peer_language_mode,
            s.llm.clone(),
            key,
            profile.map(|p| p.pinned_meeting_keys).unwrap_or_default(),
        );
        self.copilot.update_meeting_context(
            self.audio_state
                .read()
                .active_meeting
                .as_ref()
                .and_then(|m| m.window_title.clone()),
            vec![],
            aliases(s),
        );
        Ok(())
    }

    pub fn index(
        &self,
        indexer: &WorkspaceIndexer,
        p: &CopilotWorkspaceProfile,
    ) -> Result<WorkspaceBrief> {
        let hits = if p.pinned_meeting_keys.is_empty() {
            vec![]
        } else {
            self.store
                .search_historical_meetings("", &p.pinned_meeting_keys, 24)?
        };
        Ok(indexer.index(p, &hits, 6000))
    }

    pub fn client(&self) -> Result<LlmClient> {
        Ok(LlmClient::new(
            self.store.load_settings().llm,
            self.credentials.load_api_key()?,
            self.transport.clone(),
        ))
    }

    pub fn start_runtime_services(&self, app_handle: AppHandle) {
        let mut database_changed = database_watcher(self.paths.database_path());
        *self.detector.lock() = Some(WindowsMeetingDetector::new());
        let app = app_handle.clone();
        thread::spawn(move || loop {
            thread::sleep(Duration::from_millis(500));
            if app.state::<Self>().detector.lock().is_none() {
                break;
            }
            if database_changed() {
                emit(&app, "earpiece://todos-updated", ());
                emit(&app, "earpiece://timeline-updated", ());
            }
        });
        if let Err(e) = self.apply_recording_state(Some(app_handle.clone())) {
            tracing::error!("启动录音失败: {e}")
        }
        thread::spawn(move || loop {
            thread::sleep(Duration::from_secs(1));
            let state = app_handle.state::<Self>();
            let result = {
                let mut detector = state.detector.lock();
                let Some(d) = detector.as_mut() else { break };
                d.poll()
            };
            // Even when enumeration fails, enforce schedule and lock transitions.
            let meeting = result.unwrap_or_else(|e| {
                tracing::warn!("无法读取通话状态: {e}");
                None
            });
            if let Err(e) = state.meeting(&app_handle, meeting) {
                tracing::warn!("会议监听: {e}")
            }
        });
    }

    fn recording_settings(&self, c: &mut Control, app: Option<&AppHandle>) -> Result<AppSettings> {
        match self.store.try_load_settings() {
            Ok(settings) => Ok(settings),
            Err(error) => {
                // Keep the user's pause/resume intent. An unreadable restriction
                // must stop the current recorder, not just reject a new start.
                if c.active.is_some() {
                    let stopped = self.stop(c);
                    self.clear_live_turns();
                    self.audio_state.write().state = RecorderStateKind::PausedByRule;
                    if let Some(app) = app {
                        emit(
                            app,
                            "earpiece://audio-levels",
                            self.audio_state.read().clone(),
                        );
                    }
                    stopped?;
                }
                Err(anyhow!("无法读取录音设置，已暂停录音: {error}"))
            }
        }
    }

    fn meeting(&self, app: &AppHandle, meeting: Option<ActiveMeeting>) -> Result<()> {
        let mut c = self.control.lock();
        let old = self.audio_state.read().active_meeting.clone();
        if c.shutdown {
            return Ok(());
        }
        let s = self.recording_settings(&mut c, Some(app))?;
        if old == meeting {
            if self
                .recorder
                .lock()
                .as_ref()
                .is_some_and(|r| !r.is_running())
                || c.worker.as_ref().is_some_and(|w| w.is_finished())
            {
                if let Err(e) = self.stop(&mut c) {
                    tracing::warn!("录音中断，尝试重新启动: {e}");
                }
            }
            let allowed = allowed_now(&s);
            if c.active.is_some() == (allowed && c.requested.unwrap_or(meeting.is_some())) {
                return Ok(());
            }
            return self.reconcile_allowed(&mut c, &s, Some(app.clone()), allowed);
        }
        let ended = old.is_some() && meeting.is_none();
        let started = if ended { c.meeting_start.take() } else { None };
        if old.is_none() && meeting.is_some() {
            self.copilot.reset_session();
            self.clear_live_turns();
        }
        self.audio_state.write().active_meeting = meeting.clone();
        self.copilot.update_meeting_context(
            meeting.as_ref().and_then(|m| m.window_title.clone()),
            vec![],
            aliases(&s),
        );
        let result = self.reconcile(&mut c, &s, Some(app.clone()));
        drop(c);
        emit(app, "earpiece://meeting-state", &meeting);
        if old.is_none() && meeting.is_some() && s.copilot_auto_popup_in_call {
            crate::show(app, "hud")?;
        }
        if ended {
            emit(app, "earpiece://timeline-updated", ());
            if let Some(start) =
                started.filter(|_| s.llm.enabled && s.llm.auto_summarize_conversations)
            {
                let app = app.clone();
                tauri::async_runtime::spawn(async move {
                    let state = app.state::<Self>();
                    if let Err(e) = crate::commands::summarize_latest(&app, &state, start).await {
                        tracing::warn!("自动总结失败: {e}")
                    }
                });
            }
        }
        result
    }

    pub fn apply_recording_state(&self, app_handle: Option<AppHandle>) -> Result<()> {
        let mut c = self.control.lock();
        let s = self.recording_settings(&mut c, app_handle.as_ref())?;
        self.reconcile(&mut c, &s, app_handle)
    }

    pub fn mode_changed(&self, app: &AppHandle) -> Result<()> {
        let mut c = self.control.lock();
        let s = self.recording_settings(&mut c, Some(app))?;
        c.requested = (s.recording_mode == RecordingMode::Continuous).then_some(true);
        self.reconcile(&mut c, &s, Some(app.clone()))
    }

    pub fn toggle(&self, app: &AppHandle) -> Result<AudioLevelSnapshot> {
        let mut c = self.control.lock();
        let s = self.recording_settings(&mut c, Some(app))?;
        c.toggle(s.recording_mode);
        if let Err(e) = self.reconcile(&mut c, &s, Some(app.clone())) {
            c.requested = Some(false);
            return Err(e);
        }
        Ok(self.audio_state.read().clone())
    }

    pub fn shutdown(&self) -> Result<()> {
        self.detector.lock().take();
        let mut c = self.control.lock();
        c.shutdown = true;
        self.stop(&mut c)
    }

    fn stop(&self, c: &mut Control) -> Result<()> {
        let stopped = self
            .recorder
            .lock()
            .take()
            .map(|mut r| r.stop())
            .transpose();
        let drained = c
            .worker
            .take()
            .map(|w| w.join().map_err(|_| anyhow!("音频处理线程异常退出"))?)
            .transpose();
        let in_meeting = self.audio_state.read().active_meeting.is_some();
        if c.active.take().is_some() && (c.shutdown || !c.requested.unwrap_or(in_meeting)) {
            self.clear_live_turns();
        }
        *self.recording_started_at.write() = None;
        let mut a = self.audio_state.write();
        a.state = RecorderStateKind::Stopped;
        a.elapsed_seconds = 0;
        a.mic_level = 0.;
        a.system_level = 0.;
        stopped?;
        drained?;
        Ok(())
    }

    fn reconcile(&self, c: &mut Control, s: &AppSettings, app: Option<AppHandle>) -> Result<()> {
        self.reconcile_allowed(c, s, app, allowed_now(s))
    }

    fn reconcile_allowed(
        &self,
        c: &mut Control,
        s: &AppSettings,
        app: Option<AppHandle>,
        allowed: bool,
    ) -> Result<()> {
        if c.shutdown {
            return Ok(());
        }
        let meeting = self.audio_state.read().active_meeting.clone();
        let running = allowed && c.requested.unwrap_or(meeting.is_some());
        let system = s
            .system_audio_mode
            .capture_system(meeting.is_some(), s.mute_mic_listen_only);
        let next = running.then(|| Capture {
            mic: s.input_device_id.clone(),
            muted: s.mute_mic_listen_only,
            system,
            pid: meeting.as_ref().and_then(|m| m.pids.first().copied()),
            seconds: s.chunk_seconds,
        });
        if c.active != next {
            let result = self.stop(c);
            if !allowed {
                self.clear_live_turns();
            }
            result?;
            if let Some(cfg) = next {
                let writer =
                    ChunkWriter::with_duration(&self.paths.recordings_dir(), system, cfg.seconds)?;
                let (tx, rx) = mpsc::sync_channel(750);
                let dropped = Arc::new(AtomicI64::new(0));
                let lost = dropped.clone();
                let start = now_ms();
                let recorder = WasapiDualTrackRecorder::start(
                    DualTrackCaptureConfig {
                        mic_device_id: cfg.mic.clone(),
                        capture_system: system,
                        mute_mic_listen_only: cfg.muted,
                        process_id: cfg.pid,
                        ..Default::default()
                    },
                    move |batch| {
                        if let Err(mpsc::TrySendError::Full(batch)) = tx.try_send(batch) {
                            lost.fetch_add(
                                batch.mic.len().max(batch.system.len()) as i64,
                                Ordering::Relaxed,
                            );
                        }
                    },
                )?;
                let pipeline = Pipeline {
                    dropped,
                    app: app.clone(),
                    store: self.store.clone(),
                    service: self.sensevoice.clone(),
                    voiceprint: self.voiceprint.clone(),
                    failed: false,
                    levels: self.audio_state.clone(),
                    writer,
                    base: start,
                    tracks: Default::default(),
                    pending: vec![],
                    device: format!(
                        "{}{}",
                        s.input_device_name.as_deref().unwrap_or("麦克风"),
                        if system { " · 系统声音" } else { "" }
                    ),
                    system,
                    muted: cfg.muted,
                };
                c.worker = Some(
                    thread::Builder::new()
                        .name("earpiece-transcribe".into())
                        .spawn(move || pipeline.run(rx))?,
                );
                *self.recorder.lock() = Some(recorder);
                *self.recording_started_at.write() = Some(start);
                c.active = Some(cfg);
            }
        }
        if running && meeting.is_some() && c.meeting_start.is_none() {
            c.meeting_start = *self.recording_started_at.read();
        }
        let mut a = self.audio_state.write();
        a.is_muted_listen_only = s.mute_mic_listen_only;
        a.state = if !running {
            if !allowed && c.requested.unwrap_or(meeting.is_some()) {
                RecorderStateKind::PausedByRule
            } else if c.requested.is_none() {
                RecorderStateKind::ArmedForMeetings
            } else {
                RecorderStateKind::Stopped
            }
        } else if s.mute_mic_listen_only {
            RecorderStateKind::RecordingSystemOnly
        } else if system {
            RecorderStateKind::RecordingDualTrack
        } else {
            RecorderStateKind::RecordingMicOnly
        };
        let snapshot = a.clone();
        drop(a);
        if let Some(app) = app {
            emit(&app, "earpiece://audio-levels", snapshot)
        }
        Ok(())
    }
}

// A chunk receives its database id only after the writer has finalized the WAV.
// Sharing the pending row lets translation complete on either side of that point.
type Pending = Arc<Mutex<SegmentRecord>>;
struct Pipeline {
    app: Option<AppHandle>,
    store: Arc<Store>,
    service: Arc<SenseVoiceService>,
    voiceprint: Arc<VoiceprintService>,
    failed: bool,
    levels: Arc<RwLock<AudioLevelSnapshot>>,
    dropped: Arc<AtomicI64>,
    writer: ChunkWriter,
    base: i64,
    tracks: [LiveTranscriber; 2],
    pending: Vec<Pending>,
    device: String,
    system: bool,
    muted: bool,
}

impl Pipeline {
    fn run(mut self, rx: mpsc::Receiver<AudioFrameBatch>) -> Result<()> {
        let mut frames = 0u64;
        let mut tick = 0;
        for batch in rx {
            frames += batch.mic.len().max(batch.system.len()) as u64;
            tick += 1;
            if tick % 4 == 0 {
                let peak = |xs: &[f32]| xs.iter().fold(0f32, |v, x| v.max(x.abs())).min(1.);
                let mut a = self.levels.write();
                a.mic_level = peak(&batch.mic);
                a.system_level = peak(&batch.system);
                a.elapsed_seconds = frames / 16000;
                let snapshot = a.clone();
                drop(a);
                if let Some(app) = &self.app {
                    emit(app, "earpiece://audio-levels", snapshot)
                }
            }
            let chunks = self.writer.write(&batch.mic, &batch.system)?;
            for (i, samples) in [&batch.mic, &batch.system].into_iter().enumerate() {
                if (i == 0 && self.muted) || (i == 1 && !self.system) {
                    continue;
                }
                match self.tracks[i].push(samples, &self.service) {
                    Ok(events) => {
                        for e in events {
                            self.utterance(i, e)?
                        }
                    }
                    Err(e) => {
                        self.failed = true;
                        tracing::warn!("实时转写: {e}")
                    }
                }
            }
            for chunk in chunks {
                self.seal(chunk)?
            }
        }
        if let Some(chunk) = self.writer.finish()? {
            self.seal(chunk)?
        }
        Ok(())
    }

    fn seal(&mut self, chunk: SealedChunk) -> Result<()> {
        for i in 0..2 {
            match self.tracks[i].flush(&self.service) {
                Ok(Some(event)) => self.utterance(i, event)?,
                Err(e) => {
                    self.failed = true;
                    tracing::warn!("尾段转写: {e}")
                }
                _ => (),
            }
        }
        self.tracks = Default::default();
        let dropped_frames = self.dropped.swap(0, Ordering::Relaxed);
        let failed = std::mem::take(&mut self.failed);
        if chunk.remove_if_silent(
            self.store
                .try_load_settings()
                .is_ok_and(|s| s.delete_silent_audio),
            dropped_frames,
            failed,
            self.pending.is_empty(),
        ) {
            self.base += chunk.duration_ms as i64;
            return Ok(());
        }
        let id = self.store.insert_chunk(&ChunkRecord {
            id: 0,
            start_ms: self.base,
            duration_ms: chunk.duration_ms as i64,
            day: day_key_from_ms(self.base),
            file_path: chunk.path.to_string_lossy().into(),
            byte_count: chunk.path.metadata()?.len() as i64,
            device_name: self.device.clone(),
            dropped_frames,
            audio_state: "kept".into(),
            origin: "recorded".into(),
        })?;
        if self.pending.is_empty() {
            self.store.upsert_transcript_state(
                id,
                if failed { "failed" } else { "empty" },
                "sensevoice",
                "",
                0,
            )?;
        }
        let mut rows: Vec<_> = self.pending.iter().map(|r| r.lock()).collect();
        let segments: Vec<_> = rows.iter().map(|r| (**r).clone()).collect();
        let ids = self.store.insert_segments(id, &segments)?;
        for (row, id) in rows.iter_mut().zip(ids) {
            row.id = id
        }
        drop(rows);
        self.pending.clear();
        self.base += chunk.duration_ms as i64;
        if let Some(app) = &self.app {
            emit(app, "earpiece://timeline-updated", ())
        }
        Ok(())
    }

    fn utterance(&mut self, i: usize, event: LiveUtteranceEvent) -> Result<()> {
        let (u, samples) = match event {
            LiveUtteranceEvent::Volatile(u) => (u, None),
            LiveUtteranceEvent::Final(u, audio) => (u, Some(audio)),
        };
        let done = samples.is_some();
        let start = self.base + u.start_ms;
        let day = day_key_from_ms(start);
        // Capture before reading settings. A rapid pause/resume must also
        // invalidate work queued by the recorder but not yet polled.
        let automation = self.app.as_ref().filter(|_| done).map(|app| {
            let state = app.state::<AppState>();
            (
                app.clone(),
                state.copilot.prompt_generation(),
                state.translator.subscribe_resets(),
            )
        });
        let s = self.store.load_settings();
        let glossary = self
            .app
            .as_ref()
            .and_then(|a| a.state::<AppState>().indexer.current_brief())
            .map(|b| b.glossary_terms)
            .unwrap_or_default();
        let speakers = self.store.speakers()?;
        let names = speakers.iter().map(|v| v.name.clone()).collect::<Vec<_>>();
        let matched = samples.as_ref().and_then(|x| {
            self.voiceprint
                .identify_utterance(x, &self.store.enrollments(None).ok()?, &speakers)
        });
        let notes = self
            .store
            .notes_on_day(&day)?
            .into_iter()
            .map(|v| v.text)
            .collect::<Vec<_>>();
        let text = GlossaryCorrector::new(&glossary, &names, &notes).correct(&u.text);
        let (mut segment, role) = labeled_segment(self.base, i, u, matched);
        segment.text = text.clone();
        let peer = role == CopilotTurnRole::Peer;
        let turn = CopilotTurn {
            id: format!("{start}-{i}"),
            start_ms: start,
            role,
            speaker_name: segment.speaker_label.clone(),
            mentions_me: peer && detect_mentions_me(&text, &aliases(&s)),
            text,
            translated_text: None,
            is_final: done,
        };
        if let Some(app) = &self.app {
            publish(app, &turn)
        }
        if !done {
            return Ok(());
        }
        let row = Arc::new(Mutex::new(segment));
        self.pending.push(row.clone());
        if let Some((app, generation, mut reset)) = automation {
            if s.llm.enabled && s.copilot_enabled {
                let app = app.clone();
                let turn = turn.clone();
                tauri::async_runtime::spawn(async move {
                    app.state::<AppState>()
                        .copilot
                        .ingest_turn_at(generation, turn, |snapshot| {
                            let state = app.state::<AppState>();
                            let _guard = state.changes.lock();
                            if state.copilot.prompt_generation() == generation {
                                emit(&app, "earpiece://copilot-insight", snapshot)
                            }
                        })
                        .await;
                });
            }
            if peer && s.should_translate() {
                tauri::async_runtime::spawn(async move {
                    let state = app.state::<AppState>();
                    let key = match state.credentials.load_api_key() {
                        Ok(k) => k,
                        Err(e) => {
                            tracing::warn!("{e}");
                            return;
                        }
                    };
                    if !s.llm.is_ready(key.as_deref()) {
                        return;
                    }
                    let translation = tokio::select! {
                        biased;
                        _ = reset.changed() => return,
                        translated = state.translator.translate_if_needed(
                            &turn.text,
                            &glossary,
                            None,
                            &s.llm,
                            key.as_deref(),
                            s.peer_language_mode == PeerLanguageMode::English,
                            None,
                        ) => translated,
                    };
                    if let Some(t) = translation {
                        let _guard = state.changes.lock();
                        if reset.has_changed().unwrap_or(true) {
                            return;
                        }
                        let mut turn = turn;
                        turn.translated_text = Some(t.clone());
                        let id = {
                            let mut r = row.lock();
                            r.translated_text = Some(t.clone());
                            r.id
                        };
                        if id > 0 {
                            if let Err(e) = state.store.update_segment_translation(id, &t) {
                                tracing::warn!("{e}")
                            }
                            emit(&app, "earpiece://timeline-updated", ());
                        }
                        publish(&app, &turn)
                    }
                });
            }
        }
        Ok(())
    }
}
fn publish(app: &AppHandle, turn: &CopilotTurn) {
    if app.state::<AppState>().update_live_turn(turn) {
        emit(app, "earpiece://live-turn", turn);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use earpiece_win_audio::{read_wav_channels_16k, TranscribedUtterance};
    use tempfile::tempdir;

    #[test]
    fn watcher_detects_external_todo_commits_once() -> Result<()> {
        let temp = tempdir()?;
        let path = AppPaths::new(temp.path()).database_path();
        let reader = Store::open(&path)?;
        let writer = Store::open(&path)?;
        let mut changed = database_watcher(path);
        assert!(!changed());
        let todo = writer.add_manual_todo(serde_json::from_str(r#"{"task":"跟进"}"#)?)?;
        assert!(changed());
        assert!(!changed());
        assert!(writer.toggle_todo(&todo.id, "manual", true)?);
        assert!(changed());
        assert!(reader.list_unified_todos(false, 10)?.is_empty());
        assert!(!changed());
        Ok(())
    }

    #[test]
    fn live_snapshot_tracks_updates_translations_and_reset() -> Result<()> {
        let temp = tempdir()?;
        let state = AppState::init(AppPaths::new(temp.path()))?;
        let read = || -> Result<serde_json::Value> {
            Ok(serde_json::from_slice(&std::fs::read(
                temp.path().join("live.json"),
            )?)?)
        };
        let mut turn = CopilotTurn {
            id: "1".into(),
            start_ms: 1735429990000,
            role: CopilotTurnRole::Peer,
            text: "Hello".into(),
            translated_text: None,
            is_final: false,
            speaker_name: Some("对方".into()),
            mentions_me: false,
        };
        assert!(state.update_live_turn(&turn));
        let snapshot = read()?;
        assert!(snapshot["updatedAtMS"].as_i64().unwrap() > 0);
        assert_eq!(
            snapshot["utterances"],
            serde_json::json!([{
                "startMS": 1735429990000_i64, "text": "Hello", "isFinal": false,
                "speakerName": "对方", "track": "peer", "translatedText": null
            }])
        );
        turn.is_final = true;
        turn.translated_text = Some("你好".into());
        assert!(state.update_live_turn(&turn));
        let updated = read()?;
        assert_eq!(updated["utterances"].as_array().unwrap().len(), 1);
        assert_eq!(updated["utterances"][0]["translatedText"], "你好");
        assert_eq!(updated["utterances"][0]["isFinal"], true);
        for (role, track) in [
            (CopilotTurnRole::Me, "me"),
            (CopilotTurnRole::Mixed, "mixed"),
        ] {
            assert!(state.update_live_turn(&CopilotTurn {
                role,
                id: track.into(),
                translated_text: None,
                speaker_name: None,
                ..turn.clone()
            }));
            assert_eq!(
                read()?["utterances"].as_array().unwrap().last().unwrap()["track"],
                track
            );
        }
        state.clear_live_turns();
        assert!(!state.update_live_turn(&turn));
        assert_eq!(read()?["utterances"], serde_json::json!([]));
        Ok(())
    }

    #[cfg(not(windows))]
    #[test]
    fn meeting_grace_pause_and_resume() -> Result<()> {
        use std::time::Instant;
        let temp = tempdir()?;
        let state = AppState::init(AppPaths::new(temp.path()))?;
        let settings = state.store.load_settings();
        let mut detector = WindowsMeetingDetector::new();
        let now = Instant::now();
        let mut control = state.control.lock();
        let reconcile = |c: &mut Control, m: Option<ActiveMeeting>| -> Result<RecorderStateKind> {
            state.audio_state.write().active_meeting = m;
            state.reconcile(c, &settings, None)?;
            Ok(state.audio_state.read().state)
        };
        control.toggle(settings.recording_mode);
        assert_eq!(reconcile(&mut control, None)?, RecorderStateKind::Stopped);
        control.toggle(settings.recording_mode);
        assert_eq!(
            reconcile(&mut control, None)?,
            RecorderStateKind::ArmedForMeetings
        );
        let call = detector.update(&[(42, "zoom.exe".into())], now);
        assert_eq!(
            reconcile(&mut control, call)?,
            RecorderStateKind::RecordingDualTrack
        );
        assert_eq!(control.active.as_ref().unwrap().pid, Some(42));
        assert_eq!(
            reconcile(
                &mut control,
                detector.update(&[], now + Duration::from_secs(5))
            )?,
            RecorderStateKind::RecordingDualTrack
        );
        assert_eq!(
            reconcile(
                &mut control,
                detector.update(&[], now + Duration::from_secs(6))
            )?,
            RecorderStateKind::ArmedForMeetings
        );
        assert!(control.worker.is_none() && state.recorder.lock().is_none());
        Ok(())
    }

    #[test]
    fn schedule_boundaries_and_lock() {
        use earpiece_win_platform::recording_allowed;
        let mut s = AppSettings {
            pause_on_screen_lock: true,
            ..Default::default()
        };
        s.recording_schedule = RecordingSchedule {
            enabled: true,
            weekdays: [7].into(),
            start_minutes: 1320,
            end_minutes: 120,
        };
        assert!(!recording_allowed(&s, 7, 1319, true));
        assert!(recording_allowed(&s, 7, 1320, true));
        assert!(recording_allowed(&s, 1, 119, true));
        assert!(!recording_allowed(&s, 1, 120, true));
        assert!(!recording_allowed(&s, 1, 119, false));
        s.recording_schedule.start_minutes = 120;
        assert!(recording_allowed(&s, 7, 50, true));
        assert!(!recording_allowed(&s, 1, 50, true));
        s.recording_schedule.start_minutes = 60;
        assert!(recording_allowed(&s, 7, 60, true));
        assert!(!recording_allowed(&s, 7, 120, true));
        s.recording_schedule.enabled = false;
        assert!(!recording_allowed(&s, 1, 119, false));
    }

    #[cfg(not(windows))]
    #[test]
    fn continuous_schedule_rechecks_and_unlock_preserves_pause() -> Result<()> {
        let temp = tempdir()?;
        let paths = AppPaths::new(temp.path());
        let mut s = AppSettings {
            recording_mode: RecordingMode::Continuous,
            start_recording_at_launch: true,
            pause_on_screen_lock: true,
            delete_silent_audio: false,
            ..Default::default()
        };
        s.recording_schedule.enabled = true;
        s.recording_schedule.weekdays.clear();
        AppState::init(paths.clone())?.store.save_settings(&s)?;
        let state = AppState::init(paths)?;
        state.apply_recording_state(None)?;
        assert!(state.recorder.lock().is_none());
        assert_eq!(
            state.audio_state.read().state,
            RecorderStateKind::PausedByRule
        );
        let mut control = state.control.lock();
        s.recording_schedule.enabled = false;
        let apply = |control: &mut Control, unlocked| {
            let allowed = earpiece_win_platform::recording_allowed(&s, 2, 600, unlocked);
            state.reconcile_allowed(control, &s, None, allowed)
        };
        apply(&mut control, true)?;
        let dir = state.paths.recordings_dir();
        let deadline = std::time::Instant::now() + Duration::from_secs(3);
        while std::fs::read_dir(&dir)?.next().is_none() {
            assert!(std::time::Instant::now() < deadline, "no simulated audio");
            thread::sleep(Duration::from_millis(10));
        }
        apply(&mut control, false)?;
        assert!(control.worker.is_none() && state.recorder.lock().is_none());
        let file = state.store.chunk(1)?.unwrap();
        assert!(file.duration_ms > 0);
        thread::sleep(Duration::from_millis(100));
        assert_eq!(
            std::fs::metadata(&file.file_path)?.len(),
            file.byte_count as u64
        );
        assert_eq!(std::fs::read_dir(&dir)?.count(), 1);
        apply(&mut control, true)?;
        assert!(control.active.is_some());
        apply(&mut control, false)?;
        control.toggle(s.recording_mode);
        apply(&mut control, true)?;
        assert!(control.worker.is_none() && state.recorder.lock().is_none());
        assert_eq!(state.audio_state.read().state, RecorderStateKind::Stopped);
        Ok(())
    }

    #[test]
    fn silent_chunk_removed_but_missing_model_keeps_next_recording() -> Result<()> {
        let temp = tempdir()?;
        let state = AppState::init(AppPaths::new(temp.path()))?;
        let base = now_ms();
        let pipeline = Pipeline {
            dropped: Arc::default(),
            app: None,
            store: state.store.clone(),
            service: state.sensevoice.clone(),
            voiceprint: state.voiceprint.clone(),
            failed: false,
            levels: state.audio_state.clone(),
            writer: ChunkWriter::with_duration(&state.paths.recordings_dir(), false, 1)?,
            base,
            tracks: Default::default(),
            pending: vec![],
            device: "测试".into(),
            system: false,
            muted: false,
        };
        let (tx, rx) = mpsc::channel();
        tx.send(AudioFrameBatch {
            mic: vec![0.; 16000],
            system: vec![],
        })?;
        tx.send(AudioFrameBatch {
            mic: vec![0.2; 320],
            system: vec![],
        })?;
        drop(tx);
        pipeline.run(rx)?;
        let day = day_key_from_ms(base + 1000);
        let rows = state.store.audio_only_on_day(&day)?;
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].start_ms, base + 1000);
        assert!(rows[0].failed);
        assert_eq!(std::fs::read_dir(state.paths.recordings_dir())?.count(), 1);
        Ok(())
    }

    #[test]
    fn stereo_chunks_link_final_turns_and_flush_tail() -> Result<()> {
        let temp = tempdir()?;
        let state = AppState::init(AppPaths::new(temp.path()))?;
        let mut settings = state.store.load_settings();
        settings.delete_silent_audio = false;
        state.store.save_settings(&settings)?;
        let base = now_ms() - 3000;
        let mut p = Pipeline {
            dropped: Arc::default(),
            app: None,
            store: state.store.clone(),
            service: state.sensevoice.clone(),
            voiceprint: state.voiceprint.clone(),
            failed: false,
            levels: state.audio_state.clone(),
            writer: ChunkWriter::with_duration(&state.paths.recordings_dir(), true, 1)?,
            base,
            tracks: Default::default(),
            pending: vec![],
            device: "系统声音".into(),
            system: true,
            muted: false,
        };
        for i in 0..2 {
            let u = TranscribedUtterance {
                start_ms: 10,
                end_ms: 500,
                text: "测试语音".into(),
            };
            p.utterance(i, LiveUtteranceEvent::Volatile(u.clone()))?;
            p.utterance(i, LiveUtteranceEvent::Final(u, vec![]))?;
        }
        let (tx, rx) = mpsc::channel();
        for _ in 0..30 {
            tx.send(AudioFrameBatch {
                mic: vec![0.; 640],
                system: vec![0.; 640],
            })?
        }
        drop(tx);
        p.run(rx)?;
        let a = state.store.chunk(1)?.unwrap();
        let b = state.store.chunk(2)?.unwrap();
        assert_eq!(
            (a.duration_ms, b.duration_ms, b.start_ms),
            (1000, 200, base + 1000)
        );
        let (l, r) = read_wav_channels_16k(std::path::Path::new(&a.file_path))?;
        assert_eq!((l.len(), r.len()), (16000, 16000));
        let rows = state.store.segments_on_day(&day_key_from_ms(base + 10))?;
        assert_eq!(rows.len(), 2);
        assert!(rows
            .iter()
            .all(|r| r.chunk_id == a.id && r.start_ms == base + 10));
        assert!(rows
            .iter()
            .any(|r| r.speaker_label.as_deref() == Some("对方")));
        assert!(rows
            .iter()
            .any(|r| r.speaker_id.is_none() && r.speaker_label.as_deref() == Some("未知说话人")));
        Ok(())
    }
}
