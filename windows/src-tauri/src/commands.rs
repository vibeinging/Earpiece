use crate::state::{emit, AppState};
use anyhow::{anyhow, ensure, Result};
use earpiece_storage::{ConversationGrouper, SkillExporter, WorkspaceIndexer};
use earpiece_types::*;
use earpiece_win_audio::{
    list_audio_devices, DualTrackCaptureConfig, WasapiDualTrackRecorder, SAMPLE_RATE,
};
use earpiece_win_platform::{set_launch_at_login, ReleaseUpdater};
use serde::Serialize;
use std::{collections::BTreeMap, path::PathBuf, sync::mpsc, time::Duration};
use tauri::{AppHandle, Manager, State};
use uuid::Uuid;

#[derive(Debug, Serialize)]
pub struct CommandError(String);
impl<E: Into<anyhow::Error>> From<E> for CommandError {
    fn from(value: E) -> Self {
        Self(format!("{:#}", value.into()))
    }
}
type Response<T> = std::result::Result<T, CommandError>;

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TimelineDayPayload {
    day: String,
    conversations: Vec<Conversation>,
    audio_only: Vec<AudioOnlyRecord>,
    summaries: BTreeMap<i64, ConversationSummaryRecord>,
    notes: Vec<NoteRecord>,
    speakers: Vec<SpeakerRecord>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SkillExportResult {
    directory: PathBuf,
    skill_markdown_path: PathBuf,
    reader_script_path: PathBuf,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BootstrapPayload {
    settings: AppSettings,
    has_api_key: bool,
    llm_ready: bool,
    days: Vec<DaySummary>,
    today: TimelineDayPayload,
    todos: Vec<UnifiedTodoItem>,
    profiles: Vec<CopilotWorkspaceProfile>,
    active_brief: Option<WorkspaceBrief>,
    audio: AudioLevelSnapshot,
    audio_devices: Vec<AudioDeviceInfo>,
    sense_voice_status: ModelStatus,
    voiceprint_status: ModelStatus,
    self_voice_enrolled: bool,
    stealth_status: StealthWindowStatus,
    insight: CopilotInsightSnapshot,
    live_turns: Vec<CopilotTurn>,
    chat_messages: Vec<CopilotChatMessage>,
    data_dir: PathBuf,
}

// Serde rename_all on an enum only renames variants, not their fields.
pub struct ModelStatus(LocalModelStatus);
impl Serialize for ModelStatus {
    fn serialize<S: serde::Serializer>(
        &self,
        serializer: S,
    ) -> std::result::Result<S::Ok, S::Error> {
        match &self.0 {
            LocalModelStatus::Ready {
                bytes,
                loaded_in_memory,
            } => {
                serde_json::json!({"state":"ready","bytes":bytes,"loadedInMemory":loaded_in_memory})
                    .serialize(serializer)
            }
            other => other.serialize(serializer),
        }
    }
}

fn timeline(state: &AppState, day: String) -> Result<TimelineDayPayload> {
    let store = &state.store;
    let notes = store.notes_on_day(&day)?;
    let summaries = store.summaries_on_day(&day)?;
    let mut conversations = ConversationGrouper::group(
        &store.segments_on_day(&day)?,
        &summaries,
        &notes,
        &store.chunks_on_day(&day)?,
    );
    conversations.sort_by_key(|c| std::cmp::Reverse(c.start_ms));
    Ok(TimelineDayPayload {
        audio_only: store.audio_only_on_day(&day)?,
        day,
        conversations,
        summaries: summaries
            .into_iter()
            .map(|s| (s.conversation_start_ms, s))
            .collect(),
        notes,
        speakers: store.speakers()?,
    })
}

#[tauri::command]
pub async fn bootstrap_state(state: State<'_, AppState>) -> Response<BootstrapPayload> {
    let store = &state.store;
    let audio_devices = tauri::async_runtime::spawn_blocking(list_audio_devices)
        .await?
        .unwrap_or_else(|e| {
            tracing::warn!("音频设备: {e}");
            vec![]
        });
    let settings = store.load_settings();
    let key = state.credentials.load_api_key()?;
    let payload = BootstrapPayload {
        has_api_key: key.is_some(),
        llm_ready: settings.llm.is_ready(key.as_deref()),
        settings,
        days: store.day_summaries(3650)?,
        today: timeline(&state, today_day_key())?,
        todos: store.list_unified_todos(true, usize::MAX)?,
        profiles: store.load_profiles()?,
        active_brief: state.indexer.current_brief(),
        audio: state.audio_state.read().clone(),
        audio_devices,
        sense_voice_status: ModelStatus(state.sensevoice.status()),
        voiceprint_status: ModelStatus(state.voiceprint.status()),
        self_voice_enrolled: store.has_self_enrollment()?,
        stealth_status: state.stealth_status.read().clone(),
        insight: state.copilot.current_snapshot(),
        live_turns: state.live_turns.read().clone(),
        chat_messages: state.copilot.chat_messages(),
        data_dir: state.paths.data_dir.clone(),
    };
    Ok(payload)
}
#[tauri::command]
pub async fn get_timeline_day(
    state: State<'_, AppState>,
    day: String,
) -> Response<TimelineDayPayload> {
    Ok(timeline(&state, day)?)
}

fn settings_change(
    state: &AppState,
    app: &AppHandle,
    change: impl FnOnce(&mut AppSettings),
) -> Result<AppSettings> {
    let _guard = state.changes.lock();
    let old = state.store.try_load_settings()?;
    let mut s = old.clone();
    change(&mut s);
    ensure!(
        s.chunk_seconds > 0 && s.chunk_seconds <= 65535,
        "录音分块时长无效"
    );
    if old.start_at_login != s.start_at_login {
        set_launch_at_login(s.start_at_login)?
    }
    if old.stealth_exclude_from_capture != s.stealth_exclude_from_capture {
        crate::protect(app, state, s.stealth_exclude_from_capture)?;
    }
    state.store.save_settings(&s)?;
    let translation_changed = s.copilot_enabled != old.copilot_enabled
        || s.llm != old.llm
        || s.peer_language_mode != old.peer_language_mode
        || s.auto_translate_enabled != old.auto_translate_enabled;
    if translation_changed {
        state.translator.clear_cache();
    }
    state.configure(
        &s,
        s.active_workspace_profile_id != old.active_workspace_profile_id,
    )?;
    if old.recording_mode != s.recording_mode {
        state.mode_changed(app)?
    } else {
        state.apply_recording_state(Some(app.clone()))?
    }
    if old.floating_todo_enabled != s.floating_todo_enabled {
        crate::visibility(app, "floating-todo", s.floating_todo_enabled)?;
    }
    if translation_changed || s.auto_prompt_enabled != old.auto_prompt_enabled {
        emit(app, "earpiece://timeline-updated", ());
    }
    Ok(s)
}
#[tauri::command]
pub fn update_settings(
    state: State<'_, AppState>,
    app: AppHandle,
    settings: AppSettings,
) -> Response<AppSettings> {
    Ok(settings_change(&state, &app, |s| {
        let old_mode = s.peer_language_mode;
        let old_translate = s.auto_translate_enabled;
        *s = settings;
        if old_mode != s.peer_language_mode {
            s.set_peer_language_mode(s.peer_language_mode);
        } else if old_translate != s.auto_translate_enabled {
            s.set_copilot_automation(None, Some(s.auto_translate_enabled));
        }
    })?)
}
fn key_change(state: &AppState, key: Option<&str>) -> Result<bool> {
    let _guard = state.changes.lock();
    if let Some(key) = key {
        state.credentials.save_api_key(key.trim())?
    } else {
        state.credentials.delete_api_key()?
    }
    state.translator.clear_cache();
    state.configure(&state.store.load_settings(), false)?;
    Ok(true)
}
#[tauri::command]
pub fn save_api_key(state: State<'_, AppState>, app: AppHandle, api_key: String) -> Response<bool> {
    let saved = key_change(&state, Some(&api_key))?;
    emit(&app, "earpiece://timeline-updated", ());
    Ok(saved)
}
#[tauri::command]
pub fn delete_api_key(state: State<'_, AppState>, app: AppHandle) -> Response<bool> {
    let deleted = key_change(&state, None)?;
    emit(&app, "earpiece://timeline-updated", ());
    Ok(deleted)
}
#[tauri::command]
pub async fn test_llm_connection(state: State<'_, AppState>) -> Response<String> {
    Ok(state.client()?.test_connection().await?)
}
#[tauri::command]
pub async fn set_recording_mode(
    state: State<'_, AppState>,
    app: AppHandle,
    mode: RecordingMode,
) -> Response<AudioLevelSnapshot> {
    settings_change(&state, &app, |s| s.recording_mode = mode)?;
    Ok(state.audio_state.read().clone())
}
#[tauri::command]
pub async fn toggle_recording(
    state: State<'_, AppState>,
    app: AppHandle,
) -> Response<AudioLevelSnapshot> {
    Ok(state.toggle(&app)?)
}
#[tauri::command]
pub async fn set_mute_mic_listen_only(
    state: State<'_, AppState>,
    app: AppHandle,
    muted: bool,
) -> Response<AudioLevelSnapshot> {
    settings_change(&state, &app, |s| s.mute_mic_listen_only = muted)?;
    Ok(state.audio_state.read().clone())
}
#[tauri::command]
pub fn set_peer_language_mode(
    state: State<'_, AppState>,
    app: AppHandle,
    mode: PeerLanguageMode,
) -> Response<AppSettings> {
    Ok(settings_change(&state, &app, |s| {
        s.set_peer_language_mode(mode)
    })?)
}
#[tauri::command]
pub fn set_copilot_automation(
    state: State<'_, AppState>,
    app: AppHandle,
    auto_prompt_enabled: Option<bool>,
    auto_translate_enabled: Option<bool>,
) -> Response<AppSettings> {
    Ok(settings_change(&state, &app, |s| {
        s.set_copilot_automation(auto_prompt_enabled, auto_translate_enabled)
    })?)
}
#[tauri::command]
pub fn add_note(
    state: State<'_, AppState>,
    app: AppHandle,
    day: String,
    text: String,
    conversation_start_ms: Option<i64>,
) -> Response<NoteRecord> {
    let note = state
        .store
        .add_note(&day, text.trim(), conversation_start_ms)?;
    emit(&app, "earpiece://timeline-updated", ());
    Ok(note)
}
#[tauri::command]
pub fn delete_note(state: State<'_, AppState>, app: AppHandle, id: i64) -> Response<()> {
    state.store.delete_note(id)?;
    emit(&app, "earpiece://timeline-updated", ());
    Ok(())
}

async fn summarize(
    app: &AppHandle,
    state: &AppState,
    c: Conversation,
) -> Result<ConversationSummaryRecord> {
    let summary = state.client()?.summarize_conversation(&c).await?;
    state.store.save_summary(&summary)?;
    emit(app, "earpiece://timeline-updated", ());
    emit(app, "earpiece://todos-updated", ());
    Ok(state
        .store
        .summaries_on_day(&summary.day)?
        .into_iter()
        .find(|v| v.conversation_start_ms == summary.conversation_start_ms)
        .unwrap_or(summary))
}
pub async fn summarize_latest(app: &AppHandle, state: &AppState, start: i64) -> Result<()> {
    let end = now_ms();
    let mut day = day_key_from_ms(end);
    loop {
        if let Some(c) = timeline(state, day.clone())?
            .conversations
            .into_iter()
            .find(|c| c.end_ms >= start && c.start_ms <= end && !c.segments.is_empty())
        {
            summarize(app, state, c).await?;
            break;
        }
        if day == day_key_from_ms(start) {
            break;
        }
        day = day_key_from_ms(start);
    }
    Ok(())
}
#[tauri::command]
pub async fn summarize_conversation(
    state: State<'_, AppState>,
    app: AppHandle,
    day: String,
    conversation_start_ms: i64,
) -> Response<ConversationSummaryRecord> {
    let c = timeline(&state, day)?
        .conversations
        .into_iter()
        .find(|v| v.start_ms == conversation_start_ms)
        .ok_or_else(|| anyhow!("未找到会话"))?;
    Ok(summarize(&app, &state, c).await?)
}
fn speaker(state: &AppState, name: &str, is_self: bool) -> Result<String> {
    let name = name.trim();
    ensure!(!name.is_empty(), "说话人姓名为空");
    let id = if is_self {
        "spk_self".into()
    } else {
        state
            .store
            .speakers()?
            .into_iter()
            .find(|s| !s.is_self && s.name == name)
            .map(|s| s.id)
            .unwrap_or_else(|| Uuid::new_v4().to_string())
    };
    state.store.upsert_speaker(&SpeakerRecord {
        id: id.clone(),
        name: name.into(),
        is_self,
        source: "manual".into(),
        updated_ms: now_ms(),
    })?;
    Ok(id)
}
#[tauri::command]
pub fn assign_segment_speaker(
    state: State<'_, AppState>,
    app: AppHandle,
    segment_id: i64,
    speaker_name: String,
    is_self: bool,
) -> Response<()> {
    let id = speaker(&state, &speaker_name, is_self)?;
    state.store.update_segment_speaker(
        segment_id,
        Some(&id),
        Some(speaker_name.trim()),
        "manual",
        None,
    )?;
    emit(&app, "earpiece://timeline-updated", ());
    Ok(())
}
#[tauri::command]
pub fn list_todos(
    state: State<'_, AppState>,
    include_done: bool,
) -> Response<Vec<UnifiedTodoItem>> {
    Ok(state.store.list_unified_todos(include_done, usize::MAX)?)
}
fn manual(
    state: &AppState,
    task: String,
    owner: String,
    day: String,
    source_title: Option<String>,
    conversation_start_ms: Option<i64>,
) -> Result<UnifiedTodoItem> {
    let m = state.store.add_manual_todo(ManualTodoRecord {
        id: Uuid::new_v4().to_string(),
        task,
        owner,
        day,
        source_title,
        conversation_start_ms,
        created_ms: now_ms(),
        is_done: false,
    })?;
    Ok(UnifiedTodoItem {
        id: m.id,
        task: m.task,
        owner: m.owner,
        day: m.day,
        source_title: m.source_title,
        conversation_start_ms: m.conversation_start_ms,
        source: "manual".into(),
        is_done: false,
        time_ms: Some(m.created_ms),
        segment_id: None,
    })
}
#[tauri::command]
pub fn add_manual_todo(
    state: State<'_, AppState>,
    app: AppHandle,
    task: String,
    owner: String,
    day: String,
    source_title: Option<String>,
    conversation_start_ms: Option<i64>,
) -> Response<UnifiedTodoItem> {
    let todo = manual(
        &state,
        task,
        owner,
        day,
        source_title,
        conversation_start_ms,
    )?;
    emit(&app, "earpiece://todos-updated", ());
    Ok(todo)
}
#[tauri::command]
pub fn toggle_todo(
    state: State<'_, AppState>,
    app: AppHandle,
    id: String,
    source: String,
    is_done: bool,
) -> Response<bool> {
    let changed = state.store.toggle_todo(&id, &source, is_done)?;
    emit(&app, "earpiece://todos-updated", ());
    Ok(changed)
}
#[tauri::command]
pub fn delete_todo(
    state: State<'_, AppState>,
    app: AppHandle,
    id: String,
    source: String,
) -> Response<bool> {
    let changed = state.store.delete_todo(&id, &source)?;
    emit(&app, "earpiece://todos-updated", ());
    Ok(changed)
}
#[tauri::command]
pub async fn search_all(
    state: State<'_, AppState>,
    query: String,
    limit: usize,
) -> Response<Vec<GlobalSearchHit>> {
    Ok(state.store.search_all(&query, limit)?)
}

fn save_profile(state: &AppState, profile: CopilotWorkspaceProfile) -> Result<WorkspaceBrief> {
    let _guard = state.changes.lock();
    ensure!(!profile.id.trim().is_empty(), "工作区 ID 为空");
    let mut profiles = state.store.load_profiles()?;
    profiles.retain(|p| p.id != profile.id);
    profiles.insert(0, profile.clone());
    state.store.save_profiles(&profiles)?;
    let s = state.store.load_settings();
    if s.active_workspace_profile_id.as_ref() == Some(&profile.id) {
        state.configure(&s, true)?;
        state
            .indexer
            .current_brief()
            .ok_or_else(|| anyhow!("工作区索引为空"))
    } else {
        state.index(&WorkspaceIndexer::new(), &profile)
    }
}
fn activate(state: &AppState, id: Option<String>) -> Result<Option<WorkspaceBrief>> {
    if let Some(id) = &id {
        ensure!(
            state.store.load_profiles()?.iter().any(|p| &p.id == id),
            "工作区不存在"
        )
    }
    let mut s = state.store.try_load_settings()?;
    s.active_workspace_profile_id = id;
    state.store.save_settings(&s)?;
    state.configure(&s, true)?;
    Ok(state.indexer.current_brief())
}
#[tauri::command]
pub async fn save_workspace_profile(
    state: State<'_, AppState>,
    profile: CopilotWorkspaceProfile,
) -> Response<WorkspaceBrief> {
    Ok(save_profile(&state, profile)?)
}
#[tauri::command]
pub async fn delete_workspace_profile(
    state: State<'_, AppState>,
    profile_id: String,
) -> Response<()> {
    let _guard = state.changes.lock();
    let mut profiles = state.store.load_profiles()?;
    profiles.retain(|p| p.id != profile_id);
    if state
        .store
        .load_settings()
        .active_workspace_profile_id
        .as_ref()
        == Some(&profile_id)
    {
        activate(&state, None)?;
    }
    state.store.save_profiles(&profiles)?;
    Ok(())
}
#[tauri::command]
pub async fn activate_workspace_profile(
    state: State<'_, AppState>,
    profile_id: Option<String>,
) -> Response<Option<WorkspaceBrief>> {
    let _guard = state.changes.lock();
    Ok(activate(&state, profile_id)?)
}
#[tauri::command]
pub async fn trigger_copilot_query(
    state: State<'_, AppState>,
    app: AppHandle,
    query: String,
) -> Response<CopilotInsightSnapshot> {
    Ok(state
        .copilot
        .trigger_manual_query(query, |v| emit(&app, "earpiece://copilot-insight", v))
        .await)
}
#[tauri::command]
pub async fn send_agent_chat(
    state: State<'_, AppState>,
    app: AppHandle,
    message: String,
) -> Response<CopilotChatMessage> {
    let result = state
        .copilot
        .send_chat_message(message, |v| emit(&app, "earpiece://copilot-chat", v))
        .await;
    emit(
        &app,
        "earpiece://copilot-chat",
        state.copilot.chat_messages(),
    );
    emit(&app, "earpiece://todos-updated", ());
    Ok(result?)
}
#[tauri::command]
pub fn cancel_agent_chat(state: State<'_, AppState>, app: AppHandle) {
    state.copilot.cancel_chat();
    emit(
        &app,
        "earpiece://copilot-chat",
        state.copilot.chat_messages(),
    )
}
#[tauri::command]
pub fn clear_agent_chat(state: State<'_, AppState>, app: AppHandle) {
    state.copilot.clear_chat();
    emit(
        &app,
        "earpiece://copilot-chat",
        state.copilot.chat_messages(),
    )
}

fn progress(app: &AppHandle) -> impl FnMut(f64) + '_ {
    let mut last = -1.;
    move |v| {
        if v - last >= 0.05 {
            last = v;
            emit(app, "earpiece://model-status", v)
        }
    }
}
#[tauri::command]
pub async fn download_sensevoice_model(
    state: State<'_, AppState>,
    app: AppHandle,
) -> Response<ModelStatus> {
    let result = state.sensevoice.download(progress(&app)).await;
    emit(&app, "earpiece://model-status", ());
    Ok(ModelStatus(result?))
}
#[tauri::command]
pub fn delete_sensevoice_model(
    state: State<'_, AppState>,
    app: AppHandle,
) -> Response<ModelStatus> {
    state.sensevoice.delete()?;
    emit(&app, "earpiece://model-status", ());
    Ok(ModelStatus(state.sensevoice.status()))
}
#[tauri::command]
pub async fn download_voiceprint_model(
    state: State<'_, AppState>,
    app: AppHandle,
) -> Response<ModelStatus> {
    let result = state.voiceprint.download(progress(&app)).await;
    emit(&app, "earpiece://model-status", ());
    Ok(ModelStatus(result?))
}
fn enroll(state: &AppState) -> Result<bool> {
    let (tx, rx) = mpsc::channel();
    let mut recorder = WasapiDualTrackRecorder::start(
        DualTrackCaptureConfig {
            capture_system: false,
            mic_device_id: state.store.try_load_settings()?.input_device_id,
            ..Default::default()
        },
        move |b| {
            let _ = tx.send(b.mic);
        },
    )?;
    let mut samples = Vec::new();
    while samples.len() < 8 * SAMPLE_RATE as usize {
        samples.extend(rx.recv_timeout(Duration::from_secs(3))?)
    }
    recorder.stop()?;
    let (vector, ms) = state.voiceprint.enroll_self(&samples)?;
    let id = speaker(state, "我", true)?;
    state.store.save_enrollment(&id, &vector, ms, "campplus")?;
    Ok(true)
}
#[tauri::command]
pub async fn enroll_self_voice(app: AppHandle) -> Response<bool> {
    Ok(tauri::async_runtime::spawn_blocking(move || enroll(&app.state::<AppState>())).await??)
}
fn export(
    state: &AppState,
    destination_dir: Option<String>,
    custom_markdown: Option<String>,
) -> Result<SkillExportResult> {
    let dir = destination_dir
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| state.paths.default_skill_dir());
    let out = SkillExporter::export(&dir, &state.paths.data_dir, custom_markdown.as_deref())?;
    let _guard = state.changes.lock();
    let mut s = state.store.try_load_settings()?;
    s.custom_skill_markdown = custom_markdown;
    state.store.save_settings(&s)?;
    Ok(SkillExportResult {
        directory: out.directory,
        skill_markdown_path: out.skill_markdown_path,
        reader_script_path: out.reader_script_path,
    })
}
#[tauri::command]
pub async fn export_agent_skill(
    state: State<'_, AppState>,
    destination_dir: Option<String>,
    custom_markdown: Option<String>,
) -> Response<SkillExportResult> {
    Ok(export(&state, destination_dir, custom_markdown)?)
}
#[tauri::command]
pub async fn check_for_updates() -> Response<UpdateCheckResult> {
    Ok(ReleaseUpdater::new(env!("CARGO_PKG_VERSION"))
        .check_for_updates()
        .await?)
}
#[tauri::command]
pub fn toggle_window(app: AppHandle, label: String) -> Response<bool> {
    Ok(crate::toggle(&app, &label)?)
}
#[tauri::command]
pub fn set_stealth_protection(
    state: State<'_, AppState>,
    app: AppHandle,
    enabled: bool,
) -> Response<StealthWindowStatus> {
    settings_change(&state, &app, |s| s.stealth_exclude_from_capture = enabled)?;
    Ok(state.stealth_status.read().clone())
}
fn audio_path(state: &AppState, id: i64) -> Result<Option<String>> {
    let Some(chunk) = state.store.chunk(id)? else {
        return Ok(None);
    };
    if chunk.audio_state != "kept" {
        return Ok(None);
    }
    let path = PathBuf::from(chunk.file_path);
    if !path.is_file()
        || path.extension().is_none_or(|e| e != "wav")
        || !path
            .canonicalize()?
            .starts_with(state.paths.recordings_dir().canonicalize()?)
    {
        return Ok(None);
    }
    Ok(Some(path.to_string_lossy().into_owned()))
}
#[tauri::command]
pub fn get_chunk_audio_path(state: State<'_, AppState>, chunk_id: i64) -> Response<Option<String>> {
    Ok(audio_path(&state, chunk_id)?)
}
fn retry_audio(state: &AppState, id: i64) -> Result<()> {
    let chunk = state
        .store
        .chunk(id)?
        .ok_or_else(|| anyhow!("找不到录音"))?;
    let path = audio_path(state, id)?.ok_or_else(|| anyhow!("录音已清理或不存在"))?;
    ensure!(
        state
            .store
            .audio_only_on_day(&chunk.day)?
            .iter()
            .any(|a| a.chunk_id == id),
        "已有转写"
    );
    let start = std::time::Instant::now();
    let result = (|| -> Result<Vec<SegmentRecord>> {
        let speakers = state.store.speakers()?;
        let enrollments = state.store.enrollments(None).unwrap_or_default();
        let mut rows = Vec::new();
        earpiece_win_audio::visit_recording(
            std::path::Path::new(&path),
            |offset, track, samples| {
                for u in state.sensevoice.transcribe_segments(samples)? {
                    let speech = &samples[u.start_ms as usize * 16..u.end_ms as usize * 16];
                    let matched =
                        state
                            .voiceprint
                            .identify_utterance(speech, &enrollments, &speakers);
                    let (row, _) = earpiece_win_audio::labeled_segment(
                        chunk.start_ms + offset,
                        track,
                        u,
                        matched,
                    );
                    rows.push(row);
                }
                Ok(())
            },
        )?;
        rows.sort_by_key(|r| r.start_ms);
        Ok(rows)
    })();
    state.store.finish_retry(
        id,
        result.as_deref().unwrap_or_default(),
        result.is_err(),
        start.elapsed().as_millis() as i64,
    )?;
    ensure!(!result?.is_empty(), "未识别到文字，已保留原声");
    Ok(())
}

#[tauri::command]
pub async fn retry_chunk_transcription(app: AppHandle, chunk_id: i64) -> Response<()> {
    let handle = app.clone();
    let result = tauri::async_runtime::spawn_blocking(move || {
        retry_audio(&handle.state::<AppState>(), chunk_id)
    })
    .await?;
    emit(&app, "earpiece://timeline-updated", ());
    Ok(result?)
}

#[tauri::command]
pub fn quit_app(app: AppHandle) {
    app.exit(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use earpiece_win_platform::AppPaths;
    use tempfile::tempdir;

    #[test]
    fn audio_only_retry_preserves_wav_and_never_duplicates_segments() -> Result<()> {
        let temp = tempdir()?;
        let state = AppState::init(AppPaths::new(temp.path()))?;
        let mut writer = earpiece_win_audio::ChunkWriter::new(&state.paths.recordings_dir(), true)?;
        writer.write(&[0.; 320], &[0.1; 320])?;
        let file = writer.finish()?.unwrap();
        let original = std::fs::read(&file.path)?;
        let day = today_day_key();
        let base = now_ms();
        let id = state.store.insert_chunk(&ChunkRecord {
            id: 0,
            start_ms: base,
            duration_ms: 20,
            day: day.clone(),
            file_path: file.path.to_string_lossy().into(),
            byte_count: original.len() as i64,
            device_name: "测试".into(),
            dropped_frames: 0,
            audio_state: "kept".into(),
            origin: "recorded".into(),
        })?;
        let before = timeline(&state, day.clone())?;
        assert!(before.conversations.is_empty());
        assert_eq!(before.audio_only[0].chunk_id, id);
        assert!(!before.audio_only[0].failed);
        // A real WAV with speech-like samples but no local model or runtime.
        assert!(retry_audio(&state, id).is_err());
        assert_eq!(std::fs::read(audio_path(&state, id)?.unwrap())?, original);
        assert!(timeline(&state, day.clone())?.audio_only[0].failed);
        let (row, _) = earpiece_win_audio::labeled_segment(
            base,
            1,
            earpiece_win_audio::TranscribedUtterance {
                start_ms: 0,
                end_ms: 20,
                text: "测试".into(),
            },
            None,
        );
        state
            .store
            .finish_retry(id, std::slice::from_ref(&row), false, 20)?;
        assert!(state.store.finish_retry(id, &[row], false, 20).is_err());
        assert!(retry_audio(&state, id).is_err());
        assert_eq!(state.store.recent_segments(10)?.len(), 1);
        assert!(timeline(&state, day)?.audio_only.is_empty());
        state.store.mark_chunk_audio_state(id, "expired")?;
        assert!(audio_path(&state, id)?.is_none());
        Ok(())
    }

    #[test]
    fn desktop_round_trip() -> Result<()> {
        let temp = tempdir()?;
        let paths = AppPaths::new(temp.path().join("data"));
        let state = AppState::init(paths.clone())?;
        assert!(paths.database_path().is_file());
        assert_eq!(
            state.audio_state.read().state,
            RecorderStateKind::ArmedForMeetings
        );
        let root = temp.path().join("project");
        std::fs::create_dir(&root)?;
        std::fs::write(root.join("lib.rs"), "pub fn meeting_archive() { }")?;
        let mut profile = CopilotWorkspaceProfile::new("测试");
        profile.folder_paths.push(root.to_string_lossy().into());
        assert_eq!(save_profile(&state, profile.clone())?.indexed_file_count, 1);
        assert!(state.indexer.current_brief().is_none());
        activate(&state, Some(profile.id.clone()))?;
        assert!(activate(&state, Some("missing".into())).is_err());
        let day = today_day_key();
        let note = state.store.add_note(&day, "上线前验收 Nimbus", Some(42))?;
        let todo = manual(
            &state,
            "验收 Nimbus".into(),
            "我".into(),
            day.clone(),
            None,
            Some(42),
        )?;
        assert!(state.store.toggle_todo(&todo.id, &todo.source, true)?);
        assert!(state.store.list_unified_todos(false, 10)?.is_empty());
        let out = export(
            &state,
            Some(temp.path().join("skill").to_string_lossy().into()),
            Some("# Nimbus".into()),
        )?;
        assert!(out.reader_script_path.is_file());
        assert!(std::fs::read_to_string(out.skill_markdown_path)?.contains("Nimbus"));
        drop(state);
        let state = AppState::init(paths)?;
        assert_eq!(
            state.store.load_settings().custom_skill_markdown.as_deref(),
            Some("# Nimbus")
        );
        assert_eq!(
            state.indexer.current_brief().unwrap().profile_id,
            Some(profile.id)
        );
        assert!(!state
            .indexer
            .search_workspace("meeting_archive", 5)
            .is_empty());
        assert_eq!(timeline(&state, day)?.notes, vec![note.clone()]);
        assert!(state
            .store
            .search_all("Nimbus", 10)?
            .iter()
            .any(|h| h.kind == GlobalSearchHitKind::Note));
        assert!(state.store.list_unified_todos(true, 10)?[0].is_done);
        assert!(state.store.delete_todo(&todo.id, &todo.source)?);
        state.store.delete_note(note.id)?;
        assert!(state.store.search_all("Nimbus", 10)?.is_empty());
        assert!(activate(&state, None)?.is_none());
        Ok(())
    }

    // On Windows the system vault ignores the test data directory.
    #[cfg(not(windows))]
    #[test]
    fn isolated_credentials() -> Result<()> {
        let dir = tempdir()?;
        let paths = AppPaths::new(dir.path());
        let state = AppState::init(paths.clone())?;
        assert!(key_change(&state, Some(" ")).is_err());
        key_change(&state, Some("test-only"))?;
        drop(state);
        let state = AppState::init(paths)?;
        assert_eq!(
            state.credentials.load_api_key()?.as_deref(),
            Some("test-only")
        );
        key_change(&state, None)?;
        assert!(state.credentials.load_api_key()?.is_none());
        Ok(())
    }

    #[test]
    fn ready_wire_format() {
        let status = ModelStatus(LocalModelStatus::Ready {
            bytes: 7,
            loaded_in_memory: true,
        });
        assert_eq!(
            serde_json::to_value(status).unwrap(),
            serde_json::json!({"state":"ready","bytes":7,"loadedInMemory":true})
        );
    }
}
