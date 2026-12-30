/** Canonical shared DTOs and `/earpiece` RPC contracts between Host and Browser Client. */

export const EARPIECE_RPC_CHANNEL = '/earpiece' as const
export const EARPIECE_PLUGIN_ID = '@vibeinging/dsh-earpiece' as const
export const EARPIECE_RELEASE_URL = 'https://github.com/vibeinging/Earpiece/releases' as const
export const EARPIECE_HOMEPAGE_URL = 'https://vibeinging.github.io/Earpiece/' as const

export interface EarpieceLiveUtterance {
  readonly startMs: number
  readonly text: string
  readonly isFinal: boolean
  readonly speakerLabel: string | null
  readonly track: 'me' | 'peer' | 'mixed' | null
  readonly translatedText: string | null
}

export interface EarpieceLiveSnapshot {
  readonly isLive: boolean
  readonly updatedAtMs: number | null
  readonly utterances: readonly EarpieceLiveUtterance[]
  readonly recentCommittedCount: number
}

export interface EarpieceMeetingSummaryItem {
  readonly day: string
  readonly conversationStartMs: number
  readonly conversationEndMs: number
  readonly title: string
  readonly summary: string
  readonly keyPoints: readonly string[]
  readonly pendingTodoCount: number
  readonly totalTodoCount: number
  readonly segmentCount: number
  readonly speakers: readonly string[]
  readonly isDualTrack: boolean
  readonly isNoiseSnippet?: boolean
}

export interface EarpieceTranscriptSegment {
  readonly id: number
  readonly chunkId: number
  readonly offsetMs: number
  readonly startMs: number
  readonly endMs: number
  readonly speakerLabel: string | null
  readonly text: string
  readonly translatedText: string | null
}

export interface EarpieceNoteItem {
  readonly id: number
  readonly createdMs: number
  readonly day: string
  readonly text: string
  readonly conversationStartMs: number | null
}

export interface EarpieceTodoItem {
  readonly id: string
  readonly source: 'ai' | 'manual'
  readonly owner: string
  readonly task: string
  readonly day: string
  readonly isDone: boolean
  readonly timeMs: number | null
  readonly segmentId: number | null
  readonly conversationStartMs: number | null
  readonly sourceTitle: string | null
}

export interface EarpieceMeetingDetail {
  readonly meeting: EarpieceMeetingSummaryItem
  readonly segments: readonly EarpieceTranscriptSegment[]
  readonly notes: readonly EarpieceNoteItem[]
  readonly todos: readonly EarpieceTodoItem[]
  readonly truncated: boolean
}

export interface EarpieceSearchHit {
  readonly id: string
  readonly kind: 'summary' | 'todo' | 'note' | 'segment'
  readonly day: string
  readonly timeMs: number
  readonly conversationStartMs: number | null
  readonly speakerLabel: string | null
  readonly title: string
  readonly snippet: string
}

export type EarpieceRecorderMode = 'meetingsOnly' | 'continuous'

export type EarpiecePermissionState = 'granted' | 'denied' | 'undetermined' | 'unsupported'
export type EarpieceModelState = 'ready' | 'missing' | 'downloading' | 'error'

export interface EarpieceRecorderStatus {
  readonly controllable: boolean
  readonly running: boolean
  readonly mode: EarpieceRecorderMode
  readonly mutedMic: boolean
  readonly micLevel: number
  readonly systemLevel: number
  readonly activeMeetingName: string | null
  readonly source: 'daemon' | 'app' | 'none'
  readonly micPermission?: EarpiecePermissionState
  readonly modelStatus?: EarpieceModelState
  readonly modelProgress?: number | null
  readonly hasInputDevice?: boolean
  readonly externalAppRunning?: boolean
  readonly pendingChunks?: number
  readonly lastCallEndedAtMs?: number | null
}

export interface EarpieceOverviewResponse {
  readonly installed: boolean
  readonly dataDir: string | null
  readonly dbPath: string | null
  readonly allowTodoWrites: boolean
  readonly recorder: EarpieceRecorderStatus
  readonly live: EarpieceLiveSnapshot
  readonly meetings: readonly EarpieceMeetingSummaryItem[]
  readonly todos: readonly EarpieceTodoItem[]
  readonly pendingTodoCount: number
  readonly todayMeetingCount: number
  readonly error: string | null
}

export interface EarpieceRecorderActionRequest {
  readonly action: 'toggle' | 'start' | 'stop' | 'set_mode' | 'set_mute_mic' | 'authorize' | 'install_model' | 'install_daemon'
  readonly mode?: EarpieceRecorderMode
  readonly muted?: boolean
  readonly includeSystemAudio?: boolean
  readonly openSettings?: boolean
}

export interface EarpieceSummaryActionInput {
  readonly id?: string
  readonly owner?: string
  readonly task: string
  readonly segmentId?: number | null
  readonly timeMs?: number | null
}

export interface EarpieceSaveSummaryRequest {
  readonly day: string
  readonly conversationStartMs: number
  readonly conversationEndMs?: number
  readonly title: string
  readonly summary: string
  readonly keyPoints?: readonly string[]
  readonly actionItems?: readonly EarpieceSummaryActionInput[]
  readonly model?: string
}

export interface EarpieceSaveSummaryResponse {
  readonly day: string
  readonly conversationStartMs: number
  readonly conversationEndMs: number
  readonly title: string
  readonly todoCount: number
}

export interface EarpieceDeleteSummaryRequest {
  readonly day: string
  readonly conversationStartMs: number
}

export interface EarpieceDeleteSummaryResponse {
  readonly day: string
  readonly conversationStartMs: number
  readonly deleted: boolean
}

export interface EarpieceAddNoteRequest {
  readonly text: string
  readonly day?: string | undefined
  readonly conversationStartMs?: number | null | undefined
}

export interface EarpieceDeleteNoteRequest {
  readonly noteId: number
}

export interface EarpieceDeleteNoteResponse {
  readonly id: number
  readonly deleted: boolean
}

export interface EarpieceAddTodoRequest {
  task: string
  owner?: string
  day?: string
  conversationStartMs?: number
  sourceTitle?: string
}

export interface EarpieceDeleteTodoRequest {
  id: string
  source: 'manual' | 'ai'
}

export interface EarpieceDeleteTodoResponse {
  id: string
  deleted: boolean
}

export interface EarpieceSearchRequest {
  query?: string
  speaker?: string
  days?: number
  limit?: number
}

export interface EarpieceToggleTodoRequest {
  readonly id: string
  readonly source: 'ai' | 'manual'
  readonly isDone: boolean
}

export interface EarpieceToggleTodoResponse {
  readonly updated: boolean
  readonly id: string
  readonly isDone: boolean
}

export interface EarpieceRpcResult<T> {
  readonly ok: boolean
  readonly data?: T
  readonly error?: string
}
