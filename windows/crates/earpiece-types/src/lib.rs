use std::collections::{BTreeSet, HashSet};

use chrono::{Local, TimeZone};
use serde::{Deserialize, Serialize};
use thiserror::Error;
use uuid::Uuid;

// ============================================================================
// Common Time Helpers (matching Mac DayTime semantics)
// ============================================================================

pub fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

pub fn day_key_from_ms(ms: i64) -> String {
    match Local.timestamp_millis_opt(ms).single() {
        Some(dt) => dt.format("%Y-%m-%d").to_string(),
        None => Local::now().format("%Y-%m-%d").to_string(),
    }
}

pub fn today_day_key() -> String {
    Local::now().format("%Y-%m-%d").to_string()
}

pub fn format_hhmmss(ms: i64) -> String {
    match Local.timestamp_millis_opt(ms).single() {
        Some(dt) => dt.format("%H:%M:%S").to_string(),
        None => "00:00:00".to_string(),
    }
}

pub fn format_hhmm(ms: i64) -> String {
    match Local.timestamp_millis_opt(ms).single() {
        Some(dt) => dt.format("%H:%M").to_string(),
        None => "00:00".to_string(),
    }
}

// ============================================================================
// Core Errors
// ============================================================================

#[derive(Debug, Error)]
pub enum EarpieceError {
    #[error("storage error: {0}")]
    Storage(String),
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("serialization error: {0}")]
    Serde(#[from] serde_json::Error),
    #[error("network/llm error: {0}")]
    Llm(String),
    #[error("audio error: {0}")]
    Audio(String),
    #[error("platform error: {0}")]
    Platform(String),
    #[error("invalid argument: {0}")]
    InvalidArgument(String),
    #[error("not found: {0}")]
    NotFound(String),
    #[error("cancelled")]
    Cancelled,
}

pub type Result<T> = std::result::Result<T, EarpieceError>;

// ============================================================================
// Recording / Settings Enums & Structs (parity with Mac AppSettings + LLMSettings)
// ============================================================================

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum RecordingMode {
    Continuous,
    #[default]
    MeetingsOnly,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SystemAudioMode {
    Off,
    #[default]
    AutoInMeeting,
    Always,
}

impl SystemAudioMode {
    /// Listen-only explicitly selects the system track and disables the mic.
    pub fn capture_system(self, in_meeting: bool, listen_only: bool) -> bool {
        listen_only
            || match self {
                Self::Always => true,
                Self::AutoInMeeting => in_meeting,
                Self::Off => false,
            }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum PeerLanguageMode {
    Chinese,
    English,
    #[default]
    BilingualAuto,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum LocalAsrBackend {
    #[default]
    AutoSenseVoice,
    WindowsSpeech,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum LlmPreset {
    #[default]
    Deepseek,
    Qwen,
    Doubao,
    Openai,
    Ollama,
    Custom,
}

impl LlmPreset {
    pub fn default_base_url(self) -> &'static str {
        match self {
            Self::Deepseek => "https://api.deepseek.com/v1",
            Self::Qwen => "https://dashscope.aliyuncs.com/compatible-mode/v1",
            Self::Doubao => "https://ark.cn-beijing.volces.com/api/v3",
            Self::Openai => "https://api.openai.com/v1",
            Self::Ollama => "http://127.0.0.1:11434/v1",
            Self::Custom => "https://api.openai.com/v1",
        }
    }

    pub fn default_model(self) -> &'static str {
        match self {
            Self::Deepseek => "deepseek-chat",
            Self::Qwen => "qwen-plus",
            Self::Doubao => "doubao-1-5-pro-32k-250115",
            Self::Openai => "gpt-4o-mini",
            Self::Ollama => "qwen2.5:7b",
            Self::Custom => "gpt-4o-mini",
        }
    }

    pub fn requires_api_key(self) -> bool {
        !matches!(self, Self::Ollama)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct LlmSettings {
    pub enabled: bool,
    pub preset: LlmPreset,
    pub base_url: String,
    pub model: String,
    pub copilot_model: String,
    pub auto_optimize_overlaps: bool,
    pub auto_summarize_conversations: bool,
}

impl Default for LlmSettings {
    fn default() -> Self {
        let preset = LlmPreset::Deepseek;
        Self {
            enabled: false,
            preset,
            base_url: preset.default_base_url().to_string(),
            model: preset.default_model().to_string(),
            copilot_model: String::new(),
            auto_optimize_overlaps: true,
            auto_summarize_conversations: true,
        }
    }
}

impl LlmSettings {
    pub fn effective_copilot_model(&self) -> &str {
        let trimmed = self.copilot_model.trim();
        if trimmed.is_empty() {
            self.model.trim()
        } else {
            trimmed
        }
    }

    pub fn is_local_endpoint(&self) -> bool {
        let lower = self.base_url.trim().to_ascii_lowercase();
        lower.starts_with("http://127.0.0.1")
            || lower.starts_with("http://localhost")
            || lower.starts_with("http://[::1]")
            || lower.starts_with("https://127.0.0.1")
            || lower.starts_with("https://localhost")
    }

    pub fn requires_api_key(&self) -> bool {
        self.preset.requires_api_key() && !self.is_local_endpoint()
    }

    pub fn is_ready(&self, api_key: Option<&str>) -> bool {
        if !self.enabled {
            return false;
        }
        if self.base_url.trim().is_empty() || self.model.trim().is_empty() {
            return false;
        }
        if self.requires_api_key() {
            return api_key.map(|k| !k.trim().is_empty()).unwrap_or(false);
        }
        true
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct RecordingSchedule {
    pub enabled: bool,
    /// 1 = Sunday, 2 = Monday ... 7 = Saturday (matching Mac RecordingSchedule).
    pub weekdays: BTreeSet<u8>,
    pub start_minutes: u16,
    pub end_minutes: u16,
}

impl Default for RecordingSchedule {
    fn default() -> Self {
        Self {
            enabled: false,
            weekdays: [2, 3, 4, 5, 6].into_iter().collect(),
            start_minutes: 9 * 60,
            end_minutes: 20 * 60,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct AppSettings {
    pub start_recording_at_launch: bool,
    pub retention_days: u32,
    pub chunk_seconds: u32,
    pub start_at_login: bool,
    pub delete_silent_audio: bool,
    pub recording_schedule: RecordingSchedule,
    pub pause_on_screen_lock: bool,
    pub input_device_id: Option<String>,
    pub input_device_name: Option<String>,
    pub custom_skill_markdown: Option<String>,
    pub recording_mode: RecordingMode,
    pub system_audio_mode: SystemAudioMode,
    pub mute_mic_listen_only: bool,
    pub has_completed_onboarding: bool,
    pub llm: LlmSettings,
    pub copilot_enabled: bool,
    pub auto_prompt_enabled: bool,
    pub auto_translate_enabled: bool,
    pub copilot_auto_popup_in_call: bool,
    pub user_name_aliases: String,
    pub auto_learn_meeting_voiceprints: bool,
    pub peer_language_mode: PeerLanguageMode,
    pub asr_backend: LocalAsrBackend,
    pub active_workspace_profile_id: Option<String>,
    pub user_role_brief: String,
    pub stealth_exclude_from_capture: bool,
    pub floating_todo_enabled: bool,
}

impl Default for AppSettings {
    fn default() -> Self {
        Self {
            start_recording_at_launch: true,
            retention_days: 30,
            chunk_seconds: 300,
            start_at_login: false,
            delete_silent_audio: true,
            recording_schedule: RecordingSchedule::default(),
            pause_on_screen_lock: false,
            input_device_id: None,
            input_device_name: None,
            custom_skill_markdown: None,
            recording_mode: RecordingMode::MeetingsOnly,
            system_audio_mode: SystemAudioMode::AutoInMeeting,
            mute_mic_listen_only: false,
            has_completed_onboarding: false,
            llm: LlmSettings::default(),
            copilot_enabled: true,
            auto_prompt_enabled: true,
            auto_translate_enabled: true,
            copilot_auto_popup_in_call: true,
            user_name_aliases: String::new(),
            auto_learn_meeting_voiceprints: true,
            peer_language_mode: PeerLanguageMode::BilingualAuto,
            asr_backend: LocalAsrBackend::AutoSenseVoice,
            active_workspace_profile_id: None,
            user_role_brief: String::new(),
            stealth_exclude_from_capture: true,
            floating_todo_enabled: true,
        }
    }
}

impl AppSettings {
    pub fn set_peer_language_mode(&mut self, mode: PeerLanguageMode) {
        self.peer_language_mode = mode;
        self.auto_translate_enabled = mode != PeerLanguageMode::Chinese;
    }

    pub fn set_copilot_automation(&mut self, prompt: Option<bool>, translate: Option<bool>) {
        if let Some(enabled) = prompt {
            self.auto_prompt_enabled = enabled;
        }
        if let Some(enabled) = translate {
            self.auto_translate_enabled = enabled;
            if enabled && self.peer_language_mode == PeerLanguageMode::Chinese {
                self.peer_language_mode = PeerLanguageMode::BilingualAuto;
            }
        }
    }

    pub fn should_translate(&self) -> bool {
        self.copilot_enabled
            && self.llm.enabled
            && self.auto_translate_enabled
            && self.peer_language_mode != PeerLanguageMode::Chinese
    }
}

// ============================================================================
// Database Records (100% schema-compatible with Mac earpiece.sqlite3)
// ============================================================================

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AudioOnlyRecord {
    pub chunk_id: i64,
    pub start_ms: i64,
    pub duration_ms: i64,
    pub failed: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChunkRecord {
    pub id: i64,
    pub start_ms: i64,
    pub duration_ms: i64,
    pub day: String,
    pub file_path: String,
    pub byte_count: i64,
    pub device_name: String,
    pub dropped_frames: i64,
    pub audio_state: String,
    pub origin: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SegmentRecord {
    pub id: i64,
    pub chunk_id: i64,
    pub start_ms: i64,
    pub end_ms: i64,
    pub day: String,
    pub text: String,
    pub speaker_id: Option<String>,
    pub speaker_label: Option<String>,
    pub speaker_source: Option<String>,
    pub speaker_score: Option<f64>,
    pub refined_text: Option<String>,
    pub refined_model: Option<String>,
    pub translated_text: Option<String>,
}

impl SegmentRecord {
    pub fn display_text(&self) -> &str {
        self.refined_text
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(&self.text)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SpeakerRecord {
    pub id: String,
    pub name: String,
    pub is_self: bool,
    pub source: String,
    pub updated_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NoteRecord {
    pub id: i64,
    pub created_ms: i64,
    pub day: String,
    pub text: String,
    pub conversation_start_ms: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ActionItem {
    #[serde(default = "new_uuid")]
    pub id: String,
    #[serde(default = "default_owner")]
    pub owner: String,
    pub task: String,
    pub time_ms: Option<i64>,
    pub segment_id: Option<i64>,
    #[serde(default)]
    pub is_done: bool,
}

fn new_uuid() -> String {
    Uuid::new_v4().to_string()
}

fn default_owner() -> String {
    "待定".to_string()
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ManualTodoRecord {
    #[serde(default = "new_uuid")]
    pub id: String,
    pub task: String,
    #[serde(default = "default_self_owner")]
    pub owner: String,
    #[serde(default = "today_day_key")]
    pub day: String,
    #[serde(default = "now_ms")]
    pub created_ms: i64,
    #[serde(default)]
    pub is_done: bool,
    pub source_title: Option<String>,
    pub conversation_start_ms: Option<i64>,
}

fn default_self_owner() -> String {
    "我".to_string()
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConversationSummaryRecord {
    pub day: String,
    pub conversation_start_ms: i64,
    pub conversation_end_ms: i64,
    pub title: String,
    pub summary: String,
    pub key_points: Vec<String>,
    pub action_items: Vec<ActionItem>,
    #[serde(default)]
    pub dismissed_action_tasks: Vec<String>,
    pub model: String,
    pub updated_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Conversation {
    pub start_ms: i64,
    pub end_ms: i64,
    pub segments: Vec<SegmentRecord>,
    pub is_dual_track_call: bool,
    pub is_noise_snippet: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DaySummary {
    pub day: String,
    pub segment_count: i64,
    pub chunk_count: i64,
    pub first_ms: i64,
    pub last_ms: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum GlobalSearchHitKind {
    Summary,
    Todo,
    Note,
    Segment,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GlobalSearchHit {
    pub id: String,
    pub kind: GlobalSearchHitKind,
    pub day: String,
    pub time_ms: i64,
    pub conversation_start_ms: Option<i64>,
    pub segment: Option<SegmentRecord>,
    pub speaker_id: Option<String>,
    pub speaker_label: Option<String>,
    pub title: String,
    pub snippet: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UnifiedTodoItem {
    pub id: String,
    pub source: String, // "ai" | "manual"
    pub owner: String,
    pub task: String,
    pub day: String,
    pub is_done: bool,
    pub time_ms: Option<i64>,
    pub segment_id: Option<i64>,
    pub conversation_start_ms: Option<i64>,
    pub source_title: Option<String>,
}

// ============================================================================
// Copilot, Workspace Indexer & Mini-Pi Agent Models
// ============================================================================

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CopilotWorkspaceProfile {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub folder_paths: Vec<String>,
    #[serde(default)]
    pub pinned_meeting_keys: Vec<String>,
    #[serde(default)]
    pub session_goal: String,
    #[serde(default = "now_ms")]
    pub updated_ms: i64,
}

impl CopilotWorkspaceProfile {
    pub fn new(name: impl Into<String>) -> Self {
        let short = &Uuid::new_v4().to_string()[..8];
        Self {
            id: format!("wp_{short}"),
            name: name.into(),
            folder_paths: Vec::new(),
            pinned_meeting_keys: Vec::new(),
            session_goal: String::new(),
            updated_ms: now_ms(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum WorkspaceChunkKind {
    Code,
    Doc,
    Config,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkspaceChunk {
    pub id: String,
    pub root_path: String,
    pub relative_path: String,
    pub absolute_path: String,
    pub kind: WorkspaceChunkKind,
    pub heading_or_symbol: String,
    pub start_line: usize,
    pub end_line: usize,
    pub snippet: String,
    #[serde(default)]
    pub symbols: HashSet<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkspaceSearchHit {
    pub chunk: WorkspaceChunk,
    pub score: f64,
    pub matched_terms: Vec<String>,
    pub citation: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HistoricalMeetingHit {
    pub id: String,
    pub day: String,
    pub conversation_start_ms: i64,
    pub time_ms: i64,
    pub title: String,
    pub snippet: String,
    pub score: f64,
    pub citation: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkspaceBrief {
    pub profile_id: Option<String>,
    pub profile_name: String,
    pub prompt_context: String,
    pub glossary_terms: Vec<String>,
    pub indexed_file_count: usize,
    pub indexed_chunk_count: usize,
    pub build_elapsed_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CopilotReplyOption {
    pub stance: String,
    pub primary_text: String,
    pub chinese_hint: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CopilotEvidenceCard {
    pub id: String,
    pub query: String,
    pub conclusion: String,
    #[serde(default)]
    pub citations: Vec<String>,
    #[serde(default)]
    pub is_fact_mismatch_warning: bool,
    pub updated_ms: i64,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CopilotInsightSnapshot {
    #[serde(default)]
    pub active_search_status: String,
    pub focus: String,
    pub subtext: String,
    pub evidence: Option<CopilotEvidenceCard>,
    pub replies: Vec<CopilotReplyOption>,
    pub interjection_cue: String,
    pub is_streaming: bool,
    pub last_updated_ms: i64,
    pub last_trigger_reason: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum CopilotTurnRole {
    Me,
    Peer,
    Mixed,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CopilotTurn {
    pub id: String,
    pub start_ms: i64,
    pub role: CopilotTurnRole,
    pub text: String,
    pub translated_text: Option<String>,
    pub is_final: bool,
    pub speaker_name: Option<String>,
    pub mentions_me: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum CopilotToolStepStatus {
    Running,
    Succeeded,
    Error,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CopilotToolStep {
    pub id: String,
    pub tool_name: String,
    pub argument_summary: String,
    pub result_summary: String,
    pub status: CopilotToolStepStatus,
    pub duration_ms: Option<i64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum CopilotChatRole {
    User,
    Assistant,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CopilotChatMessage {
    pub id: String,
    pub role: CopilotChatRole,
    pub text: String,
    #[serde(default)]
    pub citations: Vec<String>,
    #[serde(default)]
    pub retrieval_query: String,
    #[serde(default)]
    pub tool_steps: Vec<CopilotToolStep>,
    #[serde(default)]
    pub is_streaming: bool,
    pub created_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FocusedMeetingBrief {
    pub day: String,
    pub conversation_start_ms: i64,
    pub title: String,
    pub summary: String,
}

// ============================================================================
// Windows Audio / Meeting / ML Status DTOs
// ============================================================================

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MeetingApp {
    TencentMeeting,
    Feishu,
    WeChat,
    WeCom,
    Zoom,
    Teams,
    DingTalk,
    Qq,
    Slack,
    Discord,
    OtherCall,
}

impl MeetingApp {
    pub fn display_name(self) -> &'static str {
        match self {
            Self::TencentMeeting => "腾讯会议",
            Self::Feishu => "飞书会议",
            Self::WeChat => "微信通话",
            Self::WeCom => "企业微信",
            Self::Zoom => "Zoom",
            Self::Teams => "Teams",
            Self::DingTalk => "钉钉",
            Self::Qq => "QQ 通话",
            Self::Slack => "Slack",
            Self::Discord => "Discord",
            Self::OtherCall => "通话/会议",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ActiveMeeting {
    pub app: MeetingApp,
    pub display_name: String,
    pub pids: Vec<u32>,
    pub window_title: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AudioDeviceInfo {
    pub id: String,
    pub name: String,
    pub is_default: bool,
    pub is_input: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum RecorderStateKind {
    Stopped,
    ArmedForMeetings,
    PausedByRule,
    RecordingMicOnly,
    RecordingDualTrack,
    RecordingSystemOnly,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AudioLevelSnapshot {
    pub state: RecorderStateKind,
    pub mic_level: f32,
    pub system_level: f32,
    pub active_meeting: Option<ActiveMeeting>,
    pub is_muted_listen_only: bool,
    pub elapsed_seconds: u64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "state")]
pub enum LocalModelStatus {
    NotDownloaded,
    Downloading { progress: f64 },
    Ready { bytes: u64, loaded_in_memory: bool },
    Failed { message: String },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StealthWindowStatus {
    pub supported: bool,
    pub active: bool,
    pub platform_note: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateCheckResult {
    pub current_version: String,
    pub latest_version: String,
    pub has_update: bool,
    pub release_url: String,
    pub download_url: Option<String>,
    pub notes: String,
}

// ============================================================================
// Cross-Crate Abstraction Traits (Enable Parallel Wave-1 Development & Testing)
// ============================================================================

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FileReadResult {
    pub output: String,
    pub citation: String,
    pub total_lines: usize,
    pub truncated: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GrepMatch {
    pub relative_path: String,
    pub line_number: usize,
    pub line: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DirEntrySummary {
    pub name: String,
    pub is_dir: bool,
    pub size_bytes: u64,
}

/// Read-only access to the indexed local workspace (implemented by `earpiece-storage`,
/// consumed by `earpiece-copilot` and Mini-Pi Agent tools).
pub trait WorkspaceProvider: Send + Sync {
    fn current_brief(&self) -> Option<WorkspaceBrief>;
    fn search_workspace(&self, query: &str, limit: usize) -> Vec<WorkspaceSearchHit>;
    fn read_lines(&self, path: &str, offset: usize, limit: usize) -> Result<FileReadResult>;
    fn grep(
        &self,
        pattern: &str,
        subpath: Option<&str>,
        glob: Option<&str>,
        ignore_case: bool,
        literal: bool,
        limit: usize,
    ) -> Result<Vec<GrepMatch>>;
    fn find_files(&self, glob: &str, subpath: Option<&str>, limit: usize) -> Result<Vec<String>>;
    fn list_dir(&self, subpath: Option<&str>, limit: usize) -> Result<Vec<DirEntrySummary>>;
    fn primary_root(&self) -> Option<String>;
}

/// Meeting & Todo storage access consumed by `earpiece-copilot` and Mini-Pi Agent tools.
pub trait MeetingStoreProvider: Send + Sync {
    fn search_historical_meetings(
        &self,
        query: &str,
        pinned_meeting_keys: &[String],
        limit: usize,
    ) -> Result<Vec<HistoricalMeetingHit>>;
    fn read_meeting_transcript(
        &self,
        day: &str,
        conversation_start_ms: Option<i64>,
        max_chars: usize,
    ) -> Result<String>;
    fn list_unified_todos(&self, include_done: bool, limit: usize) -> Result<Vec<UnifiedTodoItem>>;
    fn add_manual_todo(&self, todo: ManualTodoRecord) -> Result<ManualTodoRecord>;
    fn toggle_todo(&self, id: &str, source: &str, is_done: bool) -> Result<bool>;
    fn delete_todo(&self, id: &str, source: &str) -> Result<bool>;
}
