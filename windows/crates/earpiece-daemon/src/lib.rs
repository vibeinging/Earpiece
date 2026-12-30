//! Single-owner recorder control. WASAPI only queues frames; the writer drains
//! them before a stop, a device change or a microphone change is acknowledged.
use earpiece_storage::Store;
use earpiece_types::{
    day_key_from_ms, now_ms, ActionItem, ActiveMeeting, AppSettings, ChunkRecord,
    ConversationSummaryRecord, LocalModelStatus, ManualTodoRecord, MeetingStoreProvider,
    RecordingMode, SegmentRecord, UnifiedTodoItem,
};
use earpiece_win_audio::{
    labeled_segment, list_audio_devices, AudioFrameBatch, ChunkWriter, DualTrackCaptureConfig,
    LiveTranscriber, LiveUtteranceEvent, SealedChunk, SenseVoiceService, VoiceprintService,
    WasapiDualTrackRecorder, WindowsMeetingDetector,
};
use earpiece_win_platform::AppPaths;
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::VecDeque,
    fs,
    sync::{
        atomic::{AtomicI64, Ordering},
        mpsc, Arc,
    },
    thread,
};

pub type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;

#[derive(Deserialize)]
#[serde(tag = "cmd", rename_all = "snake_case")]
enum Command {
    Status,
    Authorize,
    InstallModel,
    SummarySave(SummaryInput),
    SummaryDelete {
        day: String,
        #[serde(rename = "conversationStartMs")]
        conversation_start_ms: i64,
    },
    NoteAdd {
        text: String,
        day: Option<String>,
        #[serde(rename = "conversationStartMs")]
        conversation_start_ms: Option<i64>,
    },
    NoteDelete {
        #[serde(rename = "noteId")]
        note_id: i64,
    },
    Start,
    Stop,
    SetMode {
        mode: RecordingMode,
    },
    SetMuteMic {
        muted: bool,
    },
    ListDevices,
    TodoToggle {
        id: String,
        source: String,
        #[serde(rename = "isDone")]
        is_done: bool,
    },
    TodoAdd(ManualTodoRecord),
    TodoDelete {
        id: String,
        source: String,
    },
    Shutdown,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SummaryInput {
    day: String,
    conversation_start_ms: i64,
    conversation_end_ms: Option<i64>,
    title: String,
    summary: String,
    #[serde(default)]
    key_points: Vec<String>,
    #[serde(default)]
    action_items: Vec<ActionItem>,
    model: Option<String>,
}

#[derive(Default, Clone, Copy)]
enum ModelDownloadState {
    #[default]
    Idle,
    Downloading(f64),
    Failed,
}

fn sensevoice(paths: &AppPaths) -> SenseVoiceService {
    SenseVoiceService::new(&paths.sensevoice_dir(), &paths.runtime_dir())
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RecorderStatus {
    pub controllable: bool,
    /// Includes meetings-only standby, so the host can stop the detector.
    pub running: bool,
    pub mode: RecordingMode,
    pub muted_mic: bool,
    pub mic_level: f32,
    pub system_level: f32,
    pub active_meeting_name: Option<String>,
    pub source: &'static str,
    pub mic_permission: &'static str,
    pub model_status: &'static str,
    pub model_progress: Option<f64>,
    pub has_input_device: bool,
    pub external_app_running: bool,
    pub pending_chunks: usize,
    pub last_call_ended_at_ms: Option<i64>,
}

#[derive(Default)]
struct Live {
    levels: [f32; 2],
    utterances: VecDeque<Value>,
}

struct Capture {
    recorder: WasapiDualTrackRecorder,
    worker: thread::JoinHandle<Result<()>>,
    muted: bool,
    system: bool,
    pid: Option<u32>,
}

impl Capture {
    fn stop(mut self) -> Result<()> {
        let stopped = self.recorder.stop();
        self.worker.join().map_err(|_| "写入录音线程异常退出")??;
        stopped?;
        Ok(())
    }
}

pub struct DaemonRuntime {
    paths: AppPaths,
    store: Arc<Store>,
    mode: RecordingMode,
    muted: bool,
    download: Arc<Mutex<ModelDownloadState>>,
    detector: Option<WindowsMeetingDetector>,
    meeting: Option<ActiveMeeting>,
    last_call_ended_at_ms: Option<i64>,
    capture: Option<Capture>,
    live: Arc<Mutex<Live>>,
}

impl DaemonRuntime {
    pub fn new(paths: AppPaths) -> Result<Self> {
        let store = Store::open(&paths.database_path())?;
        let settings = store.try_load_settings()?;
        Ok(Self {
            paths,
            store: Arc::new(store),
            mode: settings.recording_mode,
            muted: settings.mute_mic_listen_only,
            download: Default::default(),
            detector: None,
            meeting: None,
            last_call_ended_at_ms: None,
            capture: None,
            live: Default::default(),
        })
    }

    fn is_external_app_running(&self) -> bool {
        if std::env::var("EARPIECE_ASSUME_EXTERNAL_APP").as_deref() == Ok("1") {
            return true;
        }
        if self.detector.is_some() {
            return false;
        }
        let Some(live) = fs::read(self.paths.data_dir.join("live.json"))
            .ok()
            .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        else {
            return false;
        };
        live["updatedAtMS"]
            .as_i64()
            .is_some_and(|ts| (0..=15_000).contains(&now_ms().saturating_sub(ts)))
            && (live["isRecording"] == true || live["recorder"]["running"] == true)
    }

    pub fn boot_from_settings(&mut self) -> Result<()> {
        if self.store.try_load_settings()?.start_recording_at_launch {
            self.start()?;
        }
        Ok(())
    }

    fn start(&mut self) -> Result<()> {
        if !self.is_external_app_running() {
            self.detector
                .get_or_insert_with(WindowsMeetingDetector::new);
            self.tick()?;
        }
        Ok(())
    }

    fn model_status(&self) -> (&'static str, Option<f64>) {
        let state = *self.download.lock();
        if let ModelDownloadState::Downloading(progress) = state {
            return ("downloading", Some(progress));
        }
        if matches!(
            sensevoice(&self.paths).status(),
            LocalModelStatus::Ready { .. }
        ) {
            ("ready", None)
        } else if matches!(state, ModelDownloadState::Failed) {
            ("error", None)
        } else {
            ("missing", None)
        }
    }

    fn install_model(&mut self) -> Result<RecorderStatus> {
        let mut status = self.status();
        if !matches!(status.model_status, "missing" | "error") {
            return Ok(status);
        }
        let state = self.download.clone();
        let service = sensevoice(&self.paths);
        *state.lock() = ModelDownloadState::Downloading(0.);
        thread::Builder::new()
            .name("sensevoice-download".into())
            .spawn(move || {
                let result = (|| -> Result<()> {
                    let runtime = tokio::runtime::Builder::new_current_thread()
                        .enable_all()
                        .build()?;
                    runtime.block_on(service.download(|p| {
                        *state.lock() = ModelDownloadState::Downloading(p);
                    }))?;
                    Ok(())
                })();
                *state.lock() = match result {
                    Ok(()) => ModelDownloadState::Idle,
                    Err(error) => {
                        tracing::warn!("下载 SenseVoice 失败: {error}");
                        ModelDownloadState::Failed
                    }
                };
            })
            .inspect_err(|_| *self.download.lock() = ModelDownloadState::Failed)?;
        status.model_status = "downloading";
        status.model_progress = Some(0.);
        Ok(status)
    }

    fn save_summary(&self, input: SummaryInput) -> Result<Value> {
        let start = input.conversation_start_ms;
        let day = &input.day;
        let existing = || -> Result<Option<ConversationSummaryRecord>> {
            Ok(self
                .store
                .summaries_on_day(day)?
                .into_iter()
                .find(|s| s.conversation_start_ms == start))
        };
        let end = match input.conversation_end_ms {
            Some(end) => end,
            None => match existing()? {
                Some(previous) => previous.conversation_end_ms,
                None => self
                    .store
                    .segments_on_day(day)?
                    .into_iter()
                    .filter(|segment| segment.start_ms >= start)
                    .map(|segment| segment.end_ms)
                    .max()
                    .unwrap_or(start),
            },
        };
        let mut record = ConversationSummaryRecord {
            day: day.clone(),
            conversation_start_ms: start,
            conversation_end_ms: end,
            title: input.title,
            summary: input.summary,
            key_points: input.key_points,
            action_items: input.action_items,
            dismissed_action_tasks: vec![],
            model: input.model.unwrap_or_else(|| "dsh".into()),
            updated_ms: now_ms(),
        };
        // Only the stored user choices may mark generated tasks as done.
        for item in &mut record.action_items {
            item.is_done = false;
        }
        self.store.save_summary(&record)?;
        // Store reconciles completed and dismissed tasks inside its write transaction.
        let saved = existing()?.ok_or("保存后未找到纪要")?;
        Ok(
            json!({"day":day, "conversationStartMs":start, "conversationEndMs":saved.conversation_end_ms,
            "title":saved.title, "todoCount":saved.action_items.len()}),
        )
    }

    pub fn status(&self) -> RecorderStatus {
        self.recorder_status(self.is_external_app_running())
    }

    fn recorder_status(&self, external_app_running: bool) -> RecorderStatus {
        let (model_status, model_progress) = self.model_status();
        let [mic_level, system_level] = self.live.lock().levels;
        RecorderStatus {
            controllable: true,
            running: self.detector.is_some(),
            mode: self.mode,
            muted_mic: self.muted,
            mic_level,
            system_level,
            active_meeting_name: self.meeting.as_ref().map(|m| m.display_name.clone()),
            source: "daemon",
            mic_permission: "granted",
            model_status,
            model_progress,
            has_input_device: list_audio_devices()
                .is_ok_and(|devices| devices.iter().any(|d| d.is_input)),
            external_app_running,
            pending_chunks: 0,
            last_call_ended_at_ms: self.last_call_ended_at_ms,
        }
    }

    /// Returns the response and whether the caller should exit after flushing it.
    pub fn dispatch(&mut self, line: &str) -> (Value, bool) {
        let mut id = Value::Null;
        let mut shutdown = false;
        let result = (|| -> Result<Value> {
            let mut fields: serde_json::Map<String, Value> = serde_json::from_str(line)?;
            id = fields.get("id").cloned().unwrap_or_default();
            match fields.get("cmd").and_then(Value::as_str) {
                Some("todo_add") => {
                    // ManualTodoRecord generates its own ID and creation time.
                    fields.remove("id");
                    fields.remove("createdMs");
                    fields.remove("isDone");
                }
                Some("todo_toggle" | "todo_delete") => {
                    // A flat request can also use the todo ID as its correlation ID.
                    if let Some(target) = fields.remove("todoId") {
                        fields.insert("id".into(), target);
                    }
                }
                _ => {}
            }
            let command: Command = serde_json::from_value(Value::Object(fields))?;
            shutdown = matches!(command, Command::Shutdown);
            match command {
                Command::ListDevices => return Ok(json!(list_audio_devices()?)),
                Command::TodoToggle {
                    id,
                    source,
                    is_done,
                } => {
                    let updated = self.store.toggle_todo(&id, &source, is_done)?;
                    return Ok(json!({"updated":updated, "id":id, "isDone":is_done}));
                }
                Command::TodoAdd(todo) => {
                    let m = self.store.add_manual_todo(todo)?;
                    return Ok(serde_json::to_value(UnifiedTodoItem {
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
                    })?);
                }
                Command::TodoDelete { id, source } => {
                    let deleted = self.store.delete_todo(&id, &source)?;
                    return Ok(json!({"deleted":deleted, "id":id}));
                }
                Command::Status | Command::Authorize => {}
                Command::InstallModel => return Ok(json!(self.install_model()?)),
                Command::SummarySave(input) => return self.save_summary(input),
                Command::SummaryDelete {
                    day,
                    conversation_start_ms,
                } => {
                    let deleted = self.store.delete_summary(&day, conversation_start_ms)?;
                    return Ok(json!({
                        "day": day,
                        "conversationStartMs": conversation_start_ms,
                        "deleted": deleted,
                    }));
                }
                Command::NoteAdd {
                    text,
                    day,
                    conversation_start_ms,
                } => {
                    let clean = text.trim();
                    if clean.is_empty() {
                        return Err("速记内容不能为空".into());
                    }
                    let day_key = day.unwrap_or_else(|| day_key_from_ms(now_ms()));
                    let note = self
                        .store
                        .add_note(&day_key, clean, conversation_start_ms)?;
                    return Ok(json!({
                        "id": note.id,
                        "day": note.day,
                        "createdMs": note.created_ms,
                        "text": note.text,
                        "conversationStartMs": note.conversation_start_ms,
                    }));
                }
                Command::NoteDelete { note_id } => {
                    self.store.delete_note(note_id)?;
                    return Ok(json!({"id": note_id, "deleted": true}));
                }
                Command::Shutdown | Command::Stop => self.stop()?,
                Command::Start => self.start()?,
                Command::SetMode { mode } => {
                    self.mode = mode;
                    self.tick()?;
                }
                Command::SetMuteMic { muted } => {
                    self.muted = muted;
                    self.tick()?;
                }
            }
            Ok(json!(self.status()))
        })();
        let response = match result {
            Ok(data) => json!({"id":id,"ok":true,"data":data}),
            Err(error) => json!({"id":id,"ok":false,"error":error.to_string()}),
        };
        (response, shutdown)
    }

    pub fn tick(&mut self) -> Result<()> {
        let Some(detector) = &mut self.detector else {
            return Ok(());
        };
        let result = detector
            .poll()
            .map_err(Into::into)
            .and_then(|meeting| self.reconcile(meeting))
            .and_then(|()| self.snapshot());
        if result.is_err() {
            if let Err(error) = self.stop() {
                tracing::error!("录音清理失败: {error}");
            }
        }
        result
    }

    fn reconcile(&mut self, meeting: Option<ActiveMeeting>) -> Result<()> {
        let pid = meeting.as_ref().and_then(|m| m.pids.first().copied());
        let settings = self.store.try_load_settings()?;
        let system = settings
            .system_audio_mode
            .capture_system(meeting.is_some(), self.muted);
        let wanted = (self.mode == RecordingMode::Continuous || meeting.is_some())
            && earpiece_win_platform::allowed_now(&settings);
        let had_meeting = self.meeting.is_some();
        let changed = self.meeting.as_ref().map(|m| m.app) != meeting.as_ref().map(|m| m.app);
        if let Some(m) = &meeting {
            if changed {
                let _ = self
                    .store
                    .record_event("recovered", &format!("检测到「{}」通话", m.display_name));
            }
        } else if had_meeting {
            self.last_call_ended_at_ms = Some(now_ms());
        }
        self.meeting = meeting;
        if let Some(c) = &self.capture {
            if wanted
                && !changed
                && c.pid == pid
                && c.muted == self.muted
                && c.system == system
                && c.recorder.is_running()
                && !c.worker.is_finished()
            {
                return Ok(());
            }
            self.finish_capture()?;
        }
        if changed || !wanted {
            self.live.lock().utterances.clear();
        }
        if wanted {
            self.capture = Some(self.begin_capture(&settings, pid, system)?);
        }
        Ok(())
    }

    fn pipeline(&self, settings: &AppSettings, system: bool) -> Result<Pipeline> {
        let writer = ChunkWriter::with_duration(
            &self.paths.recordings_dir(),
            system,
            settings.chunk_seconds,
        )?;
        let service = sensevoice(&self.paths);
        Ok(Pipeline {
            paths: self.paths.clone(),
            writer,
            system,
            muted: self.muted,
            store: self.store.clone(),
            device: if self.muted {
                "系统声音".into()
            } else {
                format!(
                    "{}{}",
                    settings.input_device_name.as_deref().unwrap_or("麦克风"),
                    if system { " · 系统声音" } else { "" }
                )
            },
            live: self.live.clone(),
            dropped: Default::default(),
            base: now_ms(),
            failed: false,
            voiceprint: VoiceprintService::new(
                &self.paths.campplus_dir(),
                &self.paths.runtime_dir(),
            ),
            service: matches!(service.status(), LocalModelStatus::Ready { .. }).then_some(service),
            tracks: Default::default(),
            pending: vec![],
        })
    }

    fn begin_capture(
        &self,
        settings: &AppSettings,
        pid: Option<u32>,
        system: bool,
    ) -> Result<Capture> {
        let pipeline = self.pipeline(settings, system)?;
        let (tx, rx) = mpsc::sync_channel(750);
        let dropped = pipeline.dropped.clone();
        let recorder = WasapiDualTrackRecorder::start(
            DualTrackCaptureConfig {
                mic_device_id: settings.input_device_id.clone(),
                capture_system: system,
                mute_mic_listen_only: self.muted,
                process_id: pid,
                ..Default::default()
            },
            move |batch| {
                if let Err(mpsc::TrySendError::Full(batch)) = tx.try_send(batch) {
                    dropped.fetch_add(
                        batch.mic.len().max(batch.system.len()) as i64,
                        Ordering::Relaxed,
                    );
                }
            },
        )?;
        let worker = thread::Builder::new()
            .name("earpiece-writer".into())
            .spawn(move || pipeline.run(rx))?;
        Ok(Capture {
            recorder,
            worker,
            pid,
            system,
            muted: self.muted,
        })
    }

    fn finish_capture(&mut self) -> Result<()> {
        if let Some(capture) = self.capture.take() {
            capture.stop()?;
            self.live.lock().levels = [0.; 2];
        }
        Ok(())
    }

    pub fn stop(&mut self) -> Result<()> {
        if self.detector.take().is_none() {
            return Ok(());
        }
        let result = self.finish_capture();
        self.meeting = None;
        *self.live.lock() = Live::default();
        self.snapshot()?;
        result
    }

    fn snapshot(&self) -> Result<()> {
        let dir = &self.paths.data_dir;
        let tmp = dir.join(format!(".live-{}.tmp", std::process::id()));
        let payload = json!({
            "updatedAtMS":now_ms(),
            "recorder":self.recorder_status(false),
            "utterances":self.live.lock().utterances,
        });
        if let Err(error) = fs::write(&tmp, serde_json::to_vec(&payload)?)
            .and_then(|()| fs::rename(&tmp, dir.join("live.json")))
        {
            let _ = fs::remove_file(tmp);
            return Err(error.into());
        }
        Ok(())
    }
}

impl Drop for DaemonRuntime {
    fn drop(&mut self) {
        if let Err(error) = self.stop() {
            tracing::error!("停止录音失败: {error}");
        }
    }
}

struct Pipeline {
    paths: AppPaths,
    system: bool,
    muted: bool,
    writer: ChunkWriter,
    store: Arc<Store>,
    device: String,
    live: Arc<Mutex<Live>>,
    dropped: Arc<AtomicI64>,
    base: i64,
    service: Option<SenseVoiceService>,
    voiceprint: VoiceprintService,
    failed: bool,
    tracks: [LiveTranscriber; 2],
    pending: Vec<SegmentRecord>,
}

impl Pipeline {
    fn run(mut self, rx: mpsc::Receiver<AudioFrameBatch>) -> Result<()> {
        for batch in rx {
            let samples: [&[f32]; 2] = [
                if self.muted { &[] } else { &batch.mic },
                if self.system { &batch.system } else { &[] },
            ];
            self.live.lock().levels =
                samples.map(|xs| xs.iter().fold(0f32, |v, x| v.max(x.abs())).min(1.));
            let chunks = self.writer.write(samples[0], samples[1])?;
            for (i, audio) in samples.into_iter().enumerate() {
                let Some(service) = &self.service else { break };
                match self.tracks[i].push(audio, service) {
                    Ok(events) => {
                        for event in events {
                            self.utterance(i, event);
                        }
                    }
                    Err(error) => {
                        self.failed = true;
                        tracing::warn!("实时转写失败: {error}")
                    }
                }
            }
            for chunk in chunks {
                self.seal(chunk)?;
                // Pick up a newly installed model without interrupting capture.
                if self.service.is_none() {
                    let service = sensevoice(&self.paths);
                    if matches!(service.status(), LocalModelStatus::Ready { .. }) {
                        self.service = Some(service);
                    }
                }
            }
        }
        if let Some(chunk) = self.writer.finish()? {
            self.seal(chunk)?;
        }
        Ok(())
    }

    fn seal(&mut self, chunk: SealedChunk) -> Result<()> {
        for (i, mut track) in std::mem::take(&mut self.tracks).into_iter().enumerate() {
            let Some(service) = &self.service else { break };
            match track.flush(service) {
                Ok(Some(event)) => self.utterance(i, event),
                Ok(None) => (),
                Err(error) => {
                    self.failed = true;
                    tracing::warn!("尾段转写失败: {error}")
                }
            }
        }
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
            file_path: chunk.path.to_string_lossy().into_owned(),
            byte_count: chunk.path.metadata()?.len() as i64,
            device_name: self.device.clone(),
            dropped_frames,
            audio_state: "kept".into(),
            origin: "recorded".into(),
        })?;
        if self.pending.is_empty() {
            self.store.upsert_transcript_state(
                id,
                if failed || self.service.is_none() {
                    "failed"
                } else {
                    "empty"
                },
                "sensevoice",
                "",
                0,
            )?;
        }
        if !self.pending.is_empty() {
            self.store.insert_segments(id, &self.pending)?;
            self.pending.clear();
        }
        self.base += chunk.duration_ms as i64;
        Ok(())
    }

    fn utterance(&mut self, i: usize, event: LiveUtteranceEvent) {
        let (u, samples) = match event {
            LiveUtteranceEvent::Volatile(u) => (u, None),
            LiveUtteranceEvent::Final(u, audio) => (u, Some(audio)),
        };
        let done = samples.is_some();
        let start = self.base + u.start_ms;
        let track = if i == 0 { "me" } else { "peer" };
        let speakers = self.store.speakers().unwrap_or_default();
        let matched = samples.as_ref().and_then(|x| {
            self.voiceprint
                .identify_utterance(x, &self.store.enrollments(None).ok()?, &speakers)
        });
        let (segment, _) = labeled_segment(self.base, i, u, matched);
        let mut live = self.live.lock();
        live.utterances
            .retain(|row| row["isFinal"] == true || row["track"] != track);
        live.utterances.push_back(json!({
            "startMS":start,"text":segment.text,"isFinal":done,"speakerName":segment.speaker_label,"track":track
        }));
        if live.utterances.len() > 500 {
            live.utterances.pop_front();
        }
        if done {
            self.pending.push(segment);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn send(runtime: &mut DaemonRuntime, mut cmd: Value) -> Value {
        cmd["id"] = json!("1");
        let (response, exit) = runtime.dispatch(&cmd.to_string());
        assert_eq!(exit, cmd["cmd"] == "shutdown");
        assert_eq!(response["id"], "1");
        assert_eq!(response["ok"], true, "{response}");
        response["data"].clone()
    }

    #[test]
    fn boot_respects_launch_setting_and_ignores_stale_snapshots() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let mut runtime = DaemonRuntime::new(AppPaths::new(dir.path()))?;
        let mut settings = runtime.store.load_settings();
        assert!(settings.start_recording_at_launch);
        assert!(!runtime.status().running);
        settings.start_recording_at_launch = false;
        runtime.store.save_settings(&settings)?;
        runtime.boot_from_settings()?;
        assert!(!runtime.status().running);
        settings.start_recording_at_launch = true;
        runtime.store.save_settings(&settings)?;
        fs::write(
            dir.path().join("live.json"),
            json!({"updatedAtMS":now_ms()-16_000,"isRecording":true}).to_string(),
        )?;
        runtime.boot_from_settings()?;
        let status = runtime.status();
        assert!(status.running);
        assert_eq!(status.mode, RecordingMode::MeetingsOnly);
        assert!(!status.external_app_running);
        runtime.stop()?;
        assert!(!runtime.is_external_app_running());
        Ok(())
    }

    #[test]
    fn external_capture_blocks_boot_and_manual_start() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("live.json");
        let mut runtime = DaemonRuntime::new(AppPaths::new(dir.path()))?;
        for mut live in [
            json!({"isRecording":true}),
            json!({"recorder":{"running":true}}),
        ] {
            live["updatedAtMS"] = json!(now_ms());
            fs::write(&path, live.to_string())?;
            runtime.boot_from_settings()?;
            assert!(!runtime.status().running);
            let status = send(&mut runtime, json!({"cmd":"start"}));
            assert_eq!(status["externalAppRunning"], true);
            assert_eq!(status["running"], false);
            runtime.stop()?;
            assert_eq!(fs::read_to_string(&path)?, live.to_string());
        }
        Ok(())
    }

    #[test]
    fn authorize_reports_readiness_and_install_is_idempotent() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let mut runtime = DaemonRuntime::new(AppPaths::new(dir.path()))?;
        let status = send(&mut runtime, json!({"cmd":"status"}));
        assert_eq!(status["micPermission"], "granted");
        assert_eq!(status["externalAppRunning"], false);
        assert!(status["hasInputDevice"].is_boolean());
        assert_eq!(status["modelStatus"], "missing");
        assert_eq!(status.get("modelProgress"), Some(&Value::Null));
        assert_eq!(
            send(
                &mut runtime,
                json!({"cmd":"authorize","includeSystemAudio":true,
            "openSettings":false})
            ),
            status
        );
        *runtime.download.lock() = ModelDownloadState::Downloading(0.42);
        let active = send(&mut runtime, json!({"cmd":"install_model"}));
        assert_eq!(active["modelStatus"], "downloading");
        assert_eq!(active["modelProgress"], 0.42);
        *runtime.download.lock() = ModelDownloadState::Failed;
        assert_eq!(runtime.status().model_status, "error");
        let model = runtime.paths.sensevoice_dir();
        fs::create_dir_all(&model)?;
        fs::write(model.join("tokens.txt"), "tokens")?;
        fs::write(model.join("model.int8.onnx"), "model")?;
        let ready = send(&mut runtime, json!({"cmd":"install_model"}));
        assert_eq!(ready["modelStatus"], "ready");
        assert_eq!(ready["modelProgress"], Value::Null);
        Ok(())
    }

    #[test]
    fn summary_save_preserves_user_choices_and_existing_end() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let mut runtime = DaemonRuntime::new(AppPaths::new(dir.path()))?;
        let day = "2026-12-30";
        let mut request = json!({"cmd":"summary_save","day":day,"conversationStartMs":100,
            "conversationEndMs":200,"title":"会议","summary":"进展","keyPoints":["测试"],
            "actionItems":[{"id":"a","task":"补足测试","segmentId":12,"timeMs":120},
                {"id":"b","task":"通知客户"}]});
        assert_eq!(
            send(&mut runtime, request.clone()),
            json!({"day":day,"conversationStartMs":100,
            "conversationEndMs":200,"title":"会议","todoCount":2})
        );
        assert_eq!(
            send(
                &mut runtime,
                json!({"cmd":"todo_toggle","source":"ai","todoId":"a","isDone":true})
            )["updated"],
            true
        );
        assert_eq!(
            send(
                &mut runtime,
                json!({"cmd":"todo_delete","source":"ai","todoId":"b"})
            )["deleted"],
            true
        );
        request.as_object_mut().unwrap().remove("conversationEndMs");
        request["actionItems"][0]["id"] = json!("regenerated");
        request["actionItems"][0]["task"] = json!("补足测试。");
        request["title"] = json!("新版");
        let result = send(&mut runtime, request);
        assert_eq!(result["todoCount"], 1);
        assert_eq!(result["conversationEndMs"], 200);
        let saved = runtime.store.summaries_on_day(day)?.remove(0);
        assert_eq!(saved.title, "新版");
        assert_eq!(saved.model, "dsh");
        assert_eq!(saved.key_points, ["测试"]);
        assert_eq!(saved.dismissed_action_tasks, ["通知客户"]);
        assert_eq!(saved.action_items.len(), 1);
        let item = &saved.action_items[0];
        assert!(item.is_done);
        assert_eq!(item.id, "a");
        assert_eq!(item.segment_id, Some(12));
        assert_eq!(item.time_ms, Some(120));
        let next = send(
            &mut runtime,
            json!({"cmd":"summary_save","day":day,
            "conversationStartMs":300,"title":"下一场","summary":"无待办"}),
        );
        assert_eq!(next["conversationEndMs"], 300);
        assert_eq!(next["todoCount"], 0);
        Ok(())
    }

    #[test]
    fn todo_commands_persist_and_echo_request_ids() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let paths = AppPaths::new(dir.path());
        let mut runtime = DaemonRuntime::new(paths.clone())?;
        let reader = Store::open(&paths.database_path())?;
        let item = send(
            &mut runtime,
            json!({
                "cmd":"todo_add","task":"联系客户","owner":"小陈","day":"2026-12-29",
                "sourceTitle":"周会","conversationStartMs":123
            }),
        );
        let id = item["id"].as_str().unwrap();
        assert_ne!(id, "1");
        assert!(item["timeMs"].as_i64().unwrap() > 0);
        assert_eq!(
            item,
            json!({
                "id":id,"source":"manual","task":"联系客户","owner":"小陈","day":"2026-12-29",
                "sourceTitle":"周会","conversationStartMs":123,"isDone":false,
                "segmentId":null,"timeMs":item["timeMs"]
            })
        );
        assert_eq!(json!(reader.list_unified_todos(false, 10)?), json!([item]));
        let toggle = json!({"cmd":"todo_toggle","todoId":id,"source":"manual","isDone":true});
        assert_eq!(
            send(&mut runtime, toggle),
            json!({"updated":true,"id":id,"isDone":true})
        );
        assert!(reader.list_unified_todos(false, 10)?.is_empty());
        let delete = json!({"cmd":"todo_delete","id":id,"source":"manual"}).to_string();
        for deleted in [true, false] {
            assert_eq!(
                runtime.dispatch(&delete).0,
                json!({"id":id,"ok":true,"data":{"deleted":deleted,"id":id}})
            );
        }
        assert!(reader.list_unified_todos(true, 10)?.is_empty());
        let default = send(&mut runtime, json!({"cmd":"todo_add","task":"跟进"}));
        assert_eq!(default["owner"], "我");
        assert_eq!(
            default["day"],
            day_key_from_ms(default["timeMs"].as_i64().unwrap())
        );
        Ok(())
    }

    #[test]
    fn commands_and_invalid_lines_are_independent() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let mut runtime = DaemonRuntime::new(AppPaths::new(dir.path()))?;
        let initial = send(&mut runtime, json!({"cmd":"status"}));
        assert_eq!(initial["running"], false);
        assert_eq!(initial["mode"], "meetingsOnly");
        assert_eq!(initial["source"], "daemon");
        for line in [
            r#"{"id":"2","cmd":"set_mode","mode":"unknown"}"#,
            r#"{"id":"2","cmd":"set_mute_mic","muted":"true"}"#,
            r#"{"id":"2","cmd":"todo_toggle","source":"ai","isDone":"true"}"#,
            r#"{"id":"2","cmd":"todo_delete","source":"other"}"#,
            r#"{"id":"2","cmd":"todo_add","task":" "}"#,
            r#"{"id":"2","cmd":"unknown"}"#,
        ] {
            let (response, exit) = runtime.dispatch(line);
            assert!(!exit);
            assert_eq!(response["id"], "2");
            assert_eq!(response["ok"], false);
            assert!(response["error"].is_string());
        }
        assert_eq!(runtime.dispatch("{").0["ok"], false);
        assert_eq!(send(&mut runtime, json!({"cmd":"status"})), initial);
        let mode = send(&mut runtime, json!({"cmd":"set_mode","mode":"continuous"}));
        assert_eq!(mode["mode"], "continuous");
        assert_eq!(mode["running"], false);
        for muted in [true, false] {
            let status = send(&mut runtime, json!({"cmd":"set_mute_mic","muted":muted}));
            assert_eq!(status["mutedMic"], muted);
        }
        send(&mut runtime, json!({"cmd":"shutdown"}));
        assert!(!dir.path().join("live.json").exists());
        Ok(())
    }

    #[test]
    fn final_turn_replaces_preview_and_links_to_stereo_chunk() -> Result<()> {
        use earpiece_win_audio::{read_wav_channels_16k, TranscribedUtterance};
        let dir = tempfile::tempdir()?;
        let runtime = DaemonRuntime::new(AppPaths::new(dir.path()))?;
        let mut pipeline = runtime.pipeline(&AppSettings::default(), true)?;
        let base = pipeline.base;
        let turn = |text: &str| TranscribedUtterance {
            start_ms: 10,
            end_ms: 20,
            text: text.into(),
        };
        pipeline.utterance(1, LiveUtteranceEvent::Volatile(turn("开")));
        pipeline.utterance(1, LiveUtteranceEvent::Final(turn("开会"), vec![]));
        runtime.snapshot()?;
        let snapshot: Value = serde_json::from_slice(&fs::read(dir.path().join("live.json"))?)?;
        assert_eq!(
            snapshot["utterances"],
            json!([{
                "track":"peer","startMS":base+10,"speakerName":"对方","isFinal":true,"text":"开会"
            }])
        );
        let (tx, rx) = mpsc::channel();
        tx.send(AudioFrameBatch {
            mic: vec![0.25; 320],
            system: vec![0.5; 320],
        })?;
        drop(tx);
        pipeline.run(rx)?;
        let segments = runtime.store.recent_segments(10)?;
        assert_eq!(segments.len(), 1);
        assert_eq!(segments[0].text, "开会");
        let chunk = runtime.store.chunk(segments[0].chunk_id)?.unwrap();
        assert_eq!(segments[0].start_ms - chunk.start_ms, 10);
        assert_eq!(chunk.duration_ms, 20);
        let (mic, system) = read_wav_channels_16k(std::path::Path::new(&chunk.file_path))?;
        assert_eq!(mic.len(), 320);
        assert!((mic[0] - 0.25).abs() < 0.001);
        assert!((system[0] - 0.5).abs() < 0.001);
        Ok(())
    }

    #[cfg(not(windows))]
    #[test]
    fn system_track_follows_meeting_transitions_and_settings() -> Result<()> {
        use earpiece_types::SystemAudioMode;
        let dir = tempfile::tempdir()?;
        let mut runtime = DaemonRuntime::new(AppPaths::new(dir.path()))?;
        let mut s = runtime.store.load_settings();
        let mut d = WindowsMeetingDetector::new();
        let meeting = d.update(&[(42, "Zoom.exe".into())], std::time::Instant::now());
        send(&mut runtime, json!({"cmd":"start"}));
        assert!(runtime.capture.is_none());
        runtime.reconcile(meeting.clone())?;
        assert!(runtime.capture.as_ref().unwrap().system);
        s.system_audio_mode = SystemAudioMode::Off;
        runtime.store.save_settings(&s)?;
        runtime.reconcile(meeting.clone())?;
        assert!(!runtime.capture.as_ref().unwrap().system);
        runtime.reconcile(None)?;
        assert!(runtime.capture.is_none());
        s.system_audio_mode = SystemAudioMode::AutoInMeeting;
        runtime.store.save_settings(&s)?;
        send(&mut runtime, json!({"cmd":"set_mode","mode":"continuous"}));
        assert!(!runtime.capture.as_ref().unwrap().system);
        runtime.reconcile(meeting)?;
        assert!(runtime.capture.as_ref().unwrap().system);
        runtime.reconcile(None)?;
        assert!(!runtime.capture.as_ref().unwrap().system);
        s.system_audio_mode = SystemAudioMode::Always;
        runtime.store.save_settings(&s)?;
        runtime.reconcile(None)?;
        assert!(runtime.capture.as_ref().unwrap().system);
        Ok(())
    }

    #[test]
    fn disabled_tracks_are_excluded_from_wav_and_levels() -> Result<()> {
        use earpiece_win_audio::read_wav_channels_16k;
        let dir = tempfile::tempdir()?;
        let mut runtime = DaemonRuntime::new(AppPaths::new(dir.path()))?;
        for (id, listen_only) in [(1, false), (2, true)] {
            runtime.muted = listen_only;
            let s = runtime.store.load_settings();
            let system = s.system_audio_mode.capture_system(false, listen_only);
            let pipeline = runtime.pipeline(&s, system)?;
            let (tx, rx) = mpsc::channel();
            tx.send(AudioFrameBatch {
                mic: vec![0.25; 320],
                system: vec![0.5; 320],
            })?;
            drop(tx);
            pipeline.run(rx)?;
            let chunk = runtime.store.chunk(id)?.unwrap();
            let (mic, remote) = read_wav_channels_16k(std::path::Path::new(&chunk.file_path))?;
            if listen_only {
                assert_eq!(remote, vec![0.5; 320]);
                assert_eq!(mic, vec![0.; 320]);
                assert_eq!(runtime.live.lock().levels, [0., 0.5]);
            } else {
                assert!(remote.is_empty());
                assert_eq!(mic, vec![0.25; 320]);
                assert_eq!(runtime.live.lock().levels, [0.25, 0.]);
                assert!(!chunk.device_name.contains("系统声音"));
            }
        }
        Ok(())
    }

    #[cfg(not(windows))]
    #[test]
    fn daemon_observes_schedule_while_meeting_is_unchanged() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let mut runtime = DaemonRuntime::new(AppPaths::new(dir.path()))?;
        let mut s = runtime.store.load_settings();
        s.recording_schedule.enabled = true;
        s.recording_schedule.weekdays.clear();
        runtime.store.save_settings(&s)?;
        send(&mut runtime, json!({"cmd":"set_mode","mode":"continuous"}));
        send(&mut runtime, json!({"cmd":"start"}));
        assert!(runtime.capture.is_none());
        s.recording_schedule.enabled = false;
        runtime.store.save_settings(&s)?;
        runtime.tick()?;
        assert!(runtime.capture.is_some());
        s.recording_schedule.enabled = true;
        runtime.store.save_settings(&s)?;
        runtime.tick()?;
        assert!(runtime.capture.is_none());
        Ok(())
    }

    // The non-Windows recorder uses the same worker and mixer with silent inputs.
    #[cfg(not(windows))]
    #[test]
    fn standby_capture_and_shutdown_drain_audio() -> Result<()> {
        use std::time::{Duration, Instant};
        let dir = tempfile::tempdir()?;
        let paths = AppPaths::new(dir.path());
        let mut runtime = DaemonRuntime::new(paths.clone())?;
        let mut settings = runtime.store.load_settings();
        settings.delete_silent_audio = false;
        runtime.store.save_settings(&settings)?;
        let snapshot = || -> Result<Value> {
            Ok(serde_json::from_slice(&fs::read(
                dir.path().join("live.json"),
            )?)?)
        };
        assert!(send(&mut runtime, json!({"cmd":"list_devices"})).is_array());
        for _ in 0..2 {
            assert_eq!(send(&mut runtime, json!({"cmd":"start"}))["running"], true);
            assert!(runtime.capture.is_none());
        }
        send(&mut runtime, json!({"cmd":"set_mode","mode":"continuous"}));
        assert!(!runtime.capture.as_ref().unwrap().muted);
        send(&mut runtime, json!({"cmd":"set_mute_mic","muted":true}));
        assert!(runtime.capture.as_ref().unwrap().muted);
        assert_eq!(snapshot()?["recorder"]["mutedMic"], true);
        send(
            &mut runtime,
            json!({"cmd":"set_mode","mode":"meetingsOnly"}),
        );
        assert!(runtime.capture.is_none());
        assert_eq!(send(&mut runtime, json!({"cmd":"stop"}))["running"], false);
        send(&mut runtime, json!({"cmd":"set_mode","mode":"continuous"}));
        send(&mut runtime, json!({"cmd":"start"}));
        let deadline = Instant::now() + Duration::from_secs(3);
        while !fs::read_dir(paths.recordings_dir())?
            .any(|entry| entry.unwrap().path().extension().unwrap() == "part")
        {
            assert!(Instant::now() < deadline, "no audio frames received");
            thread::sleep(Duration::from_millis(10));
        }
        send(&mut runtime, json!({"cmd":"shutdown"}));
        assert_eq!(snapshot()?["recorder"]["running"], false);
        assert_eq!(snapshot()?["utterances"], json!([]));
        let chunks = runtime.store.chunks_on_day(&day_key_from_ms(now_ms()))?;
        let last = chunks.last().unwrap();
        assert!(last.duration_ms > 0);
        assert_eq!(fs::metadata(&last.file_path)?.len(), last.byte_count as u64);
        assert!(last.file_path.ends_with(".wav"));
        assert_eq!(fs::read_dir(paths.recordings_dir())?.count(), chunks.len());
        Ok(())
    }
}
