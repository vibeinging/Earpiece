// Canonical TypeScript IPC contract mirroring Rust `earpiece-types` and Tauri commands.

export type RecordingMode = "continuous" | "meetingsOnly";
export type SystemAudioMode = "off" | "autoInMeeting" | "always";
export type PeerLanguageMode = "chinese" | "english" | "bilingualAuto";
export type LocalAsrBackend = "autoSenseVoice" | "windowsSpeech";
export type LlmPreset = "deepseek" | "qwen" | "doubao" | "openai" | "ollama" | "custom";

export interface LlmSettings {
  enabled: boolean;
  preset: LlmPreset;
  baseUrl: string;
  model: string;
  copilotModel: string;
  autoOptimizeOverlaps: boolean;
  autoSummarizeConversations: boolean;
}

export interface RecordingSchedule {
  enabled: boolean;
  weekdays: number[];
  startMinutes: number;
  endMinutes: number;
}

export interface AppSettings {
  startRecordingAtLaunch: boolean;
  retentionDays: number;
  chunkSeconds: number;
  startAtLogin: boolean;
  deleteSilentAudio: boolean;
  recordingSchedule: RecordingSchedule;
  pauseOnScreenLock: boolean;
  inputDeviceId: string | null;
  inputDeviceName: string | null;
  customSkillMarkdown: string | null;
  recordingMode: RecordingMode;
  systemAudioMode: SystemAudioMode;
  muteMicListenOnly: boolean;
  hasCompletedOnboarding: boolean;
  llm: LlmSettings;
  copilotEnabled: boolean;
  autoPromptEnabled: boolean;
  autoTranslateEnabled: boolean;
  copilotAutoPopupInCall: boolean;
  userNameAliases: string;
  autoLearnMeetingVoiceprints: boolean;
  peerLanguageMode: PeerLanguageMode;
  asrBackend: LocalAsrBackend;
  activeWorkspaceProfileId: string | null;
  userRoleBrief: string;
  stealthExcludeFromCapture: boolean;
  floatingTodoEnabled: boolean;
}

export interface SegmentRecord {
  id: number;
  chunkId: number;
  startMs: number;
  endMs: number;
  day: string;
  text: string;
  speakerId: string | null;
  speakerLabel: string | null;
  speakerSource: string | null;
  speakerScore: number | null;
  refinedText: string | null;
  refinedModel: string | null;
  translatedText: string | null;
}

export interface SpeakerRecord {
  id: string;
  name: string;
  isSelf: boolean;
  source: string;
  updatedMs: number;
}

export interface NoteRecord {
  id: number;
  createdMs: number;
  day: string;
  text: string;
  conversationStartMs: number | null;
}

export interface ActionItem {
  id: string;
  owner: string;
  task: string;
  timeMs: number | null;
  segmentId: number | null;
  isDone: boolean;
}

export interface ConversationSummaryRecord {
  day: string;
  conversationStartMs: number;
  conversationEndMs: number;
  title: string;
  summary: string;
  keyPoints: string[];
  actionItems: ActionItem[];
  dismissedActionTasks: string[];
  model: string;
  updatedMs: number;
}

export interface Conversation {
  startMs: number;
  endMs: number;
  segments: SegmentRecord[];
  isDualTrackCall: boolean;
  isNoiseSnippet: boolean;
}

export interface DaySummary {
  day: string;
  segmentCount: number;
  chunkCount: number;
  firstMs: number;
  lastMs: number;
}

export interface UnifiedTodoItem {
  id: string;
  source: "ai" | "manual";
  owner: string;
  task: string;
  day: string;
  isDone: boolean;
  timeMs: number | null;
  segmentId: number | null;
  conversationStartMs: number | null;
  sourceTitle: string | null;
}

export type GlobalSearchHitKind = "summary" | "todo" | "note" | "segment";

export interface GlobalSearchHit {
  id: string;
  kind: GlobalSearchHitKind;
  day: string;
  timeMs: number;
  conversationStartMs: number | null;
  segment: SegmentRecord | null;
  speakerId: string | null;
  speakerLabel: string | null;
  title: string;
  snippet: string;
}

export interface CopilotWorkspaceProfile {
  id: string;
  name: string;
  folderPaths: string[];
  pinnedMeetingKeys: string[];
  sessionGoal: string;
  updatedMs: number;
}

export interface WorkspaceBrief {
  profileId: string | null;
  profileName: string;
  promptContext: string;
  glossaryTerms: string[];
  indexedFileCount: number;
  indexedChunkCount: number;
  buildElapsedMs: number;
}

export interface CopilotReplyOption {
  stance: string;
  primaryText: string;
  chineseHint: string | null;
}

export interface CopilotEvidenceCard {
  id: string;
  query: string;
  conclusion: string;
  citations: string[];
  isFactMismatchWarning: boolean;
  updatedMs: number;
}

export interface CopilotInsightSnapshot {
  activeSearchStatus?: string;
  focus: string;
  subtext: string;
  evidence: CopilotEvidenceCard | null;
  replies: CopilotReplyOption[];
  interjectionCue: string;
  isStreaming: boolean;
  lastUpdatedMs: number;
  lastTriggerReason: string;
}

export type CopilotTurnRole = "me" | "peer" | "mixed";

export interface CopilotTurn {
  id: string;
  startMs: number;
  role: CopilotTurnRole;
  text: string;
  translatedText: string | null;
  isFinal: boolean;
  speakerName: string | null;
  mentionsMe: boolean;
}

export type CopilotToolStepStatus = "running" | "succeeded" | "error";

export interface CopilotToolStep {
  id: string;
  toolName: string;
  argumentSummary: string;
  resultSummary: string;
  status: CopilotToolStepStatus;
  durationMs: number | null;
}

export interface CopilotChatMessage {
  id: string;
  role: "user" | "assistant";
  text: string;
  citations: string[];
  retrievalQuery: string;
  toolSteps: CopilotToolStep[];
  isStreaming: boolean;
  createdMs: number;
}

export type MeetingApp =
  | "tencentMeeting"
  | "feishu"
  | "weChat"
  | "weCom"
  | "zoom"
  | "teams"
  | "dingTalk"
  | "qq"
  | "slack"
  | "discord"
  | "otherCall";

export interface ActiveMeeting {
  app: MeetingApp;
  displayName: string;
  pids: number[];
  windowTitle: string | null;
}

export interface AudioDeviceInfo {
  id: string;
  name: string;
  isDefault: boolean;
  isInput: boolean;
}

export type RecorderStateKind =
  | "stopped"
  | "armedForMeetings"
  | "pausedByRule"
  | "recordingMicOnly"
  | "recordingDualTrack"
  | "recordingSystemOnly";

export interface AudioLevelSnapshot {
  state: RecorderStateKind;
  micLevel: number;
  systemLevel: number;
  activeMeeting: ActiveMeeting | null;
  isMutedListenOnly: boolean;
  elapsedSeconds: number;
}

export type LocalModelStatus =
  | { state: "notDownloaded" }
  | { state: "downloading"; progress: number }
  | { state: "ready"; bytes: number; loadedInMemory: boolean }
  | { state: "failed"; message: string };

export interface StealthWindowStatus {
  supported: boolean;
  active: boolean;
  platformNote: string;
}

export interface UpdateCheckResult {
  currentVersion: string;
  latestVersion: string;
  hasUpdate: boolean;
  releaseUrl: string;
  downloadUrl: string | null;
  notes: string;
}

export interface TimelineDayPayload {
  day: string;
  conversations: Conversation[];
  audioOnly: {
    chunkId: number;
    startMs: number;
    durationMs: number;
    failed: boolean;
  }[];
  summaries: Record<number, ConversationSummaryRecord>;
  notes: NoteRecord[];
  speakers: SpeakerRecord[];
}

export interface BootstrapPayload {
  settings: AppSettings;
  hasApiKey: boolean;
  llmReady: boolean;
  days: DaySummary[];
  today: TimelineDayPayload;
  todos: UnifiedTodoItem[];
  profiles: CopilotWorkspaceProfile[];
  activeBrief: WorkspaceBrief | null;
  audio: AudioLevelSnapshot;
  audioDevices: AudioDeviceInfo[];
  senseVoiceStatus: LocalModelStatus;
  voiceprintStatus: LocalModelStatus;
  selfVoiceEnrolled: boolean;
  stealthStatus: StealthWindowStatus;
  insight: CopilotInsightSnapshot;
  liveTurns: CopilotTurn[];
  chatMessages: CopilotChatMessage[];
  dataDir: string;
}

export interface SkillExportResult {
  directory: string;
  skillMarkdownPath: string;
  readerScriptPath: string;
}

// Event names emitted from Rust backend -> Frontend windows
export const IPC_EVENTS = {
  AUDIO_LEVELS: "earpiece://audio-levels",
  LIVE_TURN: "earpiece://live-turn",
  COPILOT_INSIGHT: "earpiece://copilot-insight",
  COPILOT_CHAT: "earpiece://copilot-chat",
  TIMELINE_UPDATED: "earpiece://timeline-updated",
  TODOS_UPDATED: "earpiece://todos-updated",
  MODEL_STATUS: "earpiece://model-status",
  MEETING_STATE: "earpiece://meeting-state",
  OPEN_SEARCH: "earpiece://open-search",
} as const;
