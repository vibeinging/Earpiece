import { randomUUID } from 'node:crypto'
import { readFileSync, realpathSync, statSync } from 'node:fs'
import { basename, extname, isAbsolute, join, relative, resolve, sep } from 'node:path'
import { passiveRecorder } from './daemon-bridge.ts'
import { DatabaseSync } from 'node:sqlite'
import { resolveEarpiecePaths } from './paths.ts'
import type {
  EarpieceLiveSnapshot, EarpieceLiveUtterance, EarpieceMeetingDetail, EarpieceMeetingSummaryItem,
  EarpieceNoteItem, EarpieceOverviewResponse, EarpieceSearchHit, EarpieceTodoItem,
  EarpieceToggleTodoResponse, EarpieceTranscriptSegment,
} from './types.ts'

export interface RepositoryOptions {
  dataDir?: string
  liveFreshMinutes?: number
  maxTranscriptChars?: number
  allowTodoWrites?: boolean
}

type Row = Record<string, unknown>
type Source = EarpieceTodoItem['source']
type Summary = {
  day: string, conversationStartMS: number, conversationEndMS: number,
  title: string, summary: string, keyPointsJSON: string, actionItemsJSON: string, dismissedTasksJSON: string
}
type Segment = EarpieceTranscriptSegment & {
  day: string, speakerId: string | null, rawLabel: string | null, speakerSource: string | null, score: number | null
}
type TodoGroup = { summary?: Summary, key?: string, items: unknown[] }
type MeetingOptions = { day?: string, days?: number, limit?: number }

const minute = 60_000
const str = (value: unknown) => typeof value === 'string' ? value.trim() : ''
const ms = (value: unknown) => typeof value === 'number' && Number.isSafeInteger(value) ? value : null
const record = (value: unknown): value is Row => !!value && typeof value === 'object' && !Array.isArray(value)
const bound = (n: number | undefined, fallback: number, max: number) =>
  Math.min(max, Math.max(1, ms(n) ?? fallback))

function dayKey(daysAgo = 0) {
  const date = new Date()
  date.setDate(date.getDate() - daysAgo)
  return [date.getFullYear(), String(date.getMonth() + 1).padStart(2, '0'), String(date.getDate()).padStart(2, '0')].join('-')
}

function array(raw: unknown, strict = false): unknown[] {
  try {
    const parsed: unknown = JSON.parse(String(raw))
    if (Array.isArray(parsed)) return parsed
  } catch { /* Unreadable lists must never be replaced during a write. */ }
  if (strict) throw new Error('待办 JSON 损坏，已取消写入')
  return []
}

function columns(db: DatabaseSync, table: 'chunks' | 'segments' | 'speakers' | 'notes' | 'conversation_summaries' | 'meta') {
  return new Set(db.prepare(`PRAGMA table_info(${table})`).all().map(row => String(row.name)))
}

function segments(db: DatabaseSync, where: string, params: (string | number)[], tail: string, metadataOnly = false) {
  const fields = columns(db, 'segments')
  if (!fields.size) return []
  const optional = (key: string) => fields.has(key) ? `s.${key}` : 'NULL'
  const speakers = fields.has('speakerID') && columns(db, 'speakers').size > 0
  const chunks = !metadataOnly && fields.has('chunkID') && columns(db, 'chunks').has('startMS')
  const label = optional('speakerLabel')
  const sql = `SELECT * FROM (
    SELECT s.id, s.day, s.startMS AS startMs, s.endMS AS endMs,
      COALESCE(${optional('chunkID')},0) AS chunkId,
      ${chunks ? 'COALESCE(MAX(0,s.startMS-c.startMS),0)' : '0'} AS offsetMs,
      ${optional('speakerID')} AS speakerId, ${label} AS rawLabel,
      ${optional('speakerSource')} AS speakerSource, ${optional('speakerScore')} AS score,
      COALESCE(${speakers ? "NULLIF(p.name,'')" : 'NULL'}, NULLIF(${label},'')) AS speakerLabel,
      ${metadataOnly ? "''" : `COALESCE(NULLIF(TRIM(${optional('refinedText')}),''),s.text)`} AS text,
      ${metadataOnly ? 'NULL' : optional('translatedText')} AS translatedText
    FROM segments s ${speakers ? 'LEFT JOIN speakers p ON p.id=s.speakerID' : ''}
    ${chunks ? 'LEFT JOIN chunks c ON c.id=s.chunkID' : ''}
    WHERE ${optional('mergedIntoID')} IS NULL
  ) WHERE ${where} ${tail}`
  return db.prepare(sql).all(...params) as unknown as Segment[]
}

function summaries(db: DatabaseSync, from = '', exact = false) {
  if (!columns(db, 'conversation_summaries').size) return []
  return db.prepare(`SELECT * FROM conversation_summaries WHERE day ${exact ? '=' : '>='} ? ORDER BY day, conversationStartMS`)
    .all(from) as unknown as Summary[]
}

function manualGroups(db: DatabaseSync, strict = false): TodoGroup[] {
  if (!columns(db, 'meta').size) return []
  return db.prepare("SELECT key, value FROM meta WHERE key IN ('manual_todos_v1','manual_todos') ORDER BY key DESC")
    .all().map(row => ({ key: String(row.key), items: array(row.value, strict) }))
}

function todo(group: TodoGroup, value: unknown, index: number): EarpieceTodoItem | null {
  const item = typeof value === 'string' ? { task: value } : value
  if (!record(item) || !str(item.task)) return null
  const summary = group.summary
  const day = summary?.day ?? str(item.day)
  const conversationStartMs = summary?.conversationStartMS ?? ms(item.conversationStartMS ?? item.conversationStartMs)
  return {
    id: str(item.id) || `${group.key ?? 'ai'}:${day}:${conversationStartMs}:${index}:${str(item.task)}`,
    source: summary ? 'ai' : 'manual', day, conversationStartMs,
    task: str(item.task), owner: str(item.owner) || (summary ? '待定' : '我'), isDone: item.isDone === true,
    timeMs: ms(item.timeMS ?? item.timeMs ?? item.createdMS ?? item.createdMs),
    segmentId: ms(item.segmentID ?? item.segmentId), sourceTitle: summary?.title ?? (str(item.sourceTitle) || null),
  }
}

function allTodos(db: DatabaseSync, rows = summaries(db)) {
  const groups: TodoGroup[] = rows.map(summary => ({ summary, items: array(summary.actionItemsJSON) }))
  groups.push(...manualGroups(db))
  return groups.flatMap(group => group.items.map((item, i) => todo(group, item, i)))
    .filter((item): item is EarpieceTodoItem => !!item)
    .sort((a, b) => b.day.localeCompare(a.day) || (b.timeMs ?? b.conversationStartMs ?? 0) - (a.timeMs ?? a.conversationStartMs ?? 0))
}

function notes(db: DatabaseSync, from: string, exact = false) {
  const fields = columns(db, 'notes')
  if (!fields.size) return []
  return db.prepare(`SELECT id, day, createdMS AS createdMs, text,
    ${fields.has('conversationStartMS') ? 'conversationStartMS' : 'NULL'} AS conversationStartMs
    FROM notes WHERE day ${exact ? '=' : '>='} ? ORDER BY createdMS`).all(from) as unknown as EarpieceNoteItem[]
}

// Summaries are explicit boundaries. Uncovered speech starts a new meeting after five minutes of silence.
function meetings(db: DatabaseSync, options: MeetingOptions, todos: EarpieceTodoItem[], detail = false) {
  const from = options.day || dayKey(bound(options.days, 30, 36500) - 1)
  const rows = summaries(db, from, !!options.day)
  const speech = segments(db, options.day ? 'day = ?' : 'day >= ?', [from], 'ORDER BY day,startMs,id', !detail)
  const groups: { day: string, start: number, end: number, summary: Summary | undefined, parts: Segment[] }[] = rows.map(summary => ({
    day: summary.day, start: summary.conversationStartMS, end: summary.conversationEndMS,
    summary, parts: [],
  }))
  let cursor = -1
  const count = groups.length
  let current: typeof groups[number] | undefined
  for (const part of speech) {
    while (cursor + 1 < count && groups[cursor + 1]!.start <= part.startMs) cursor++
    const anchor = groups[cursor]
    if (anchor && anchor.day === part.day && part.startMs <= anchor.end) {
      current = anchor
    } else if (!current || current.day !== part.day || part.startMs - current.end >= 5 * minute) {
      current = { day: part.day, start: part.startMs, end: part.endMs, summary: undefined, parts: [] }
      groups.push(current)
    }
    current.parts.push(part)
    current.end = Math.max(current.end, part.endMs)
  }
  const linked = new Map<string, EarpieceTodoItem[]>()
  for (const item of todos) {
    const key = `${item.day}:${item.conversationStartMs}`
    if (!linked.has(key)) linked.set(key, [])
    linked.get(key)!.push(item)
  }
  return groups.sort((a, b) => b.start - a.start).map(({ day, start, end, summary, parts }) => {
    const tasks = linked.get(`${day}:${start}`) ?? []
    const meeting: EarpieceMeetingSummaryItem = {
      day, conversationStartMs: start, conversationEndMs: end,
      title: summary?.title || `${day} ${new Date(start).toTimeString().slice(0, 5)}`,
      summary: summary?.summary ?? '', keyPoints: array(summary?.keyPointsJSON).map(str).filter(Boolean),
      totalTodoCount: tasks.length, pendingTodoCount: tasks.filter(t => !t.isDone).length,
      speakers: [...new Set(parts.map(p => p.speakerLabel).filter((s): s is string => !!s))],
      segmentCount: parts.length,
      isDualTrack: parts.some(p => p.rawLabel === '对方' || p.speakerId === 'spk_peer') ||
        (!parts.some(p => p.score !== null) && parts.filter(p => p.speakerId === 'spk_self' &&
          p.rawLabel === '我' && p.speakerSource === 'auto').length >= 2),
    }
    return { meeting, parts, todos: tasks }
  })
}

function snapshot(path: string, freshness: number, now: number) {
  const utterances: EarpieceLiveUtterance[] = []
  let updatedAtMs: number | null = null
  try {
    const value: unknown = JSON.parse(readFileSync(path, 'utf8'))
    if (record(value) && Array.isArray(value.utterances)) {
      updatedAtMs = ms(value.updatedAtMS)
      if (updatedAtMs && now - updatedAtMs <= freshness * minute && updatedAtMs <= now + minute) {
        for (const item of value.utterances) {
          if (!record(item) || !str(item.text)) continue
          const rawTrack = str(item.track)
          const track = rawTrack === 'me' || rawTrack === 'mic' ? 'me'
            : rawTrack === 'peer' || rawTrack === 'remote' ? 'peer'
              : rawTrack === 'mixed' ? 'mixed' : null
          utterances.push({
            startMs: ms(item.startMS) ?? updatedAtMs, text: str(item.text), isFinal: item.isFinal !== false,
            speakerLabel: str(item.speakerName) || str(item.speakerLabel) || (track === 'me' ? '我' : track === 'peer' ? '对方' : null),
            track, translatedText: str(item.translatedText) || null,
          })
        }
      }
    }
  } catch { /* A missing or incomplete snapshot does not invalidate committed speech. */ }
  return { updatedAtMs, utterances, isLive: utterances.length > 0 }
}

export class EarpieceRepository {
  constructor(private readonly options: RepositoryOptions = {}) {}

  get paths() { return resolveEarpiecePaths(this.options.dataDir) }
  get allowTodoWrites() { return (this.options.allowTodoWrites ?? true) === true }

  status() {
    try {
      const paths = this.paths
      return { installed: paths.exists, isLive: snapshot(paths.liveJsonPath, this.options.liveFreshMinutes ?? 15, Date.now()).isLive }
    } catch {
      // A denied directory must not break unrelated DSH turns.
      return { installed: false, isLive: false }
    }
  }

  private access<T>(operation: (db: DatabaseSync) => T, write = false): T {
    if (write && !this.allowTodoWrites) throw new Error('待办写入已禁用（allowTodoWrites=false）')
    const paths = this.paths
    if (!paths.exists) throw new Error('未找到耳返数据库')
    const db = new DatabaseSync(paths.dbPath, { readOnly: !write })
    try {
      db.exec(write ? 'PRAGMA busy_timeout = 3000; BEGIN IMMEDIATE' : 'BEGIN')
      const result = operation(db)
      db.exec('COMMIT')
      return result
    } finally {
      // Closing also rolls back an unfinished transaction.
      db.close()
    }
  }

  private live(db: DatabaseSync | null, minutes = 15, limit = 50): EarpieceLiveSnapshot {
    const now = Date.now()
    const since = now - bound(minutes, 15, 1440) * minute
    const size = bound(limit, 50, 500)
    const live = snapshot(this.paths.liveJsonPath, this.options.liveFreshMinutes ?? 15, now)
    const recent = db ? segments(db, 'startMs BETWEEN ? AND ?', [since, now], 'ORDER BY startMs DESC,id DESC LIMIT ' + size) : []
    let recentCommittedCount = recent.length
    if (db && recent.length === size) {
      const visible = columns(db, 'segments').has('mergedIntoID') ? 'AND mergedIntoID IS NULL' : ''
      const count = db.prepare(`SELECT COUNT(*) AS n FROM segments WHERE startMS BETWEEN ? AND ? ${visible}`).get(since, now)
      recentCommittedCount = Number(count?.n ?? size)
    }
    const utterances = live.utterances.filter(u => u.startMs >= since)
    const keys = new Set(utterances.map(u => JSON.stringify([u.startMs, u.text])))
    for (const s of recent) {
      if (keys.has(JSON.stringify([s.startMs, s.text]))) continue
      utterances.push({
        startMs: s.startMs, text: s.text, speakerLabel: s.speakerLabel, isFinal: true,
        track: s.rawLabel === '对方' ? 'peer' : s.speakerId === 'spk_self' ? 'me' : null,
        translatedText: s.translatedText,
      })
    }
    return { ...live, utterances: utterances.sort((a, b) => a.startMs - b.startMs).slice(-size), recentCommittedCount }
  }

  readLiveTranscript(minutes?: number, limit?: number) {
    return this.paths.exists ? this.access(db => this.live(db, minutes, limit)) : this.live(null, minutes, limit)
  }

  getOverview(options: { limitMeetings?: number, includeDoneTodos?: boolean } = {}): EarpieceOverviewResponse {
    const { exists, dataDir, dbPath } = this.paths
    const base = { recorder: passiveRecorder(exists), installed: exists, dataDir, dbPath: exists ? dbPath : null, allowTodoWrites: this.allowTodoWrites, error: null }
    if (!exists) return { ...base, live: this.live(null), meetings: [], todos: [], pendingTodoCount: 0, todayMeetingCount: 0 }
    return this.access(db => {
      const todos = allTodos(db)
      const list = meetings(db, {}, todos)
      const today = dayKey()
      return {
        ...base, live: this.live(db), meetings: list.slice(0, bound(options.limitMeetings, 10, 100)).map(m => m.meeting),
        todos: todos.filter(t => options.includeDoneTodos || !t.isDone),
        pendingTodoCount: todos.filter(t => !t.isDone).length,
        todayMeetingCount: list.filter(m => m.meeting.day === today).length,
      }
    })
  }

  getChunkAudioPath(chunkId: number): { filePath: string; contentType: string } | null {
    const { exists, dataDir } = this.paths
    if (!exists || !Number.isSafeInteger(chunkId) || chunkId <= 0) return null
    const row = this.access(db => {
      const fields = columns(db, 'chunks')
      if (!fields.has('filePath')) return null
      const kept = fields.has('audioState') ? "AND audioState='kept'" : ''
      const dayCol = fields.has('day') ? ', day' : ''
      return db.prepare(`SELECT filePath${dayCol} FROM chunks WHERE id=? ${kept}`).get(chunkId)
    })
    const path = row?.filePath
    if (typeof path !== 'string') return null
    const root = realpathSync(dataDir)
    const resolveLocal = (candidate: string) => {
      try {
        const filePath = realpathSync(candidate)
        const local = relative(root, filePath)
        if (isAbsolute(local) || local.startsWith('..' + sep) || !statSync(filePath).isFile()) return null
        switch (extname(filePath).toLowerCase()) {
          case '.wav': return { filePath, contentType: 'audio/wav' }
          case '.m4a': return { filePath, contentType: 'audio/mp4' }
          case '.caf': return { filePath, contentType: 'audio/x-caf' }
          default: return null
        }
      } catch {
        return null
      }
    }
    const direct = resolveLocal(resolve(dataDir, path))
    if (direct) return direct
    // Support relocated dataDir / copied DB where chunks.filePath holds the old absolute path.
    const day = str(row?.day)
    if (isAbsolute(path) && /^\d{4}-\d{2}-\d{2}$/.test(day)) {
      return resolveLocal(join(dataDir, 'Recordings', day, basename(path)))
    }
    return null
  }

  listMeetings(options: MeetingOptions = {}): EarpieceMeetingSummaryItem[] {
    return this.access(db => meetings(db, options, allTodos(db)).slice(0, bound(options.limit, 20, 200)).map(m => m.meeting))
  }

  readMeeting(day: string, conversationStartMs: number, maxChars?: number): EarpieceMeetingDetail {
    return this.access(db => {
      const group = meetings(db, { day }, allTodos(db, summaries(db, day, true)), true)
        .find(m => m.meeting.conversationStartMs === conversationStartMs)
      if (!group) throw new Error('未找到指定会议')
      const { meeting, parts, todos } = group
      const annotations = notes(db, day, true).filter(n => n.conversationStartMs === conversationStartMs ||
        (n.conversationStartMs === null && n.createdMs >= conversationStartMs && n.createdMs <= meeting.conversationEndMs))
      const transcript: EarpieceTranscriptSegment[] = []
      const cap = bound(this.options.maxTranscriptChars, 16000, 1_000_000)
      let left = bound(maxChars, cap, cap)
      let truncated = false
      for (const p of parts) {
        if (!left) { truncated = true; break }
        const text = p.text.slice(0, left)
        left -= text.length
        const translatedText = p.translatedText?.slice(0, left) ?? null
        left -= translatedText?.length ?? 0
        truncated ||= text !== p.text || translatedText !== p.translatedText
        transcript.push({ id: p.id, chunkId: p.chunkId, offsetMs: p.offsetMs,
          startMs: p.startMs, endMs: p.endMs, speakerLabel: p.speakerLabel, text, translatedText })
      }
      return { meeting, notes: annotations, todos, segments: transcript, truncated }
    })
  }

  search(query = '', options: { speaker?: string, days?: number, limit?: number } = {}): string[] | EarpieceSearchHit[] {
    const q = query.trim().toLowerCase()
    const speaker = options.speaker?.trim() ?? ''
    const size = bound(options.limit, 30, 200)
    const from = options.days === undefined ? '' : dayKey(bound(options.days, 30, 36500) - 1)
    return this.access(db => {
      if (!q && !speaker) {
        const names = new Set<string>()
        if (columns(db, 'speakers').size) {
          for (const row of db.prepare('SELECT name FROM speakers').all()) names.add(str(row.name))
        }
        if (columns(db, 'segments').has('speakerLabel')) {
          for (const row of db.prepare('SELECT DISTINCT speakerLabel FROM segments WHERE day >= ?').all(from)) names.add(str(row.speakerLabel))
        }
        return [...names].filter(Boolean).sort().slice(0, size)
      }
      const hits: EarpieceSearchHit[] = []
      const rows = summaries(db, from)
      const add = (hit: EarpieceSearchHit) => {
        const pos = hit.snippet.toLowerCase().indexOf(q)
        if (pos < 0 && !hit.title.toLowerCase().includes(q)) return
        const start = Math.max(0, pos - 80)
        hits.push({ ...hit, snippet: hit.snippet.slice(start, start + 360) })
      }
      if (!speaker) {
        for (const s of rows) {
          add({ kind: 'summary', id: `summary:${s.day}:${s.conversationStartMS}`, day: s.day, timeMs: s.conversationStartMS,
            conversationStartMs: s.conversationStartMS, title: s.title, speakerLabel: null,
            snippet: [s.summary, ...array(s.keyPointsJSON).map(str)].join('\n') })
        }
        for (const n of notes(db, from)) {
          add({ kind: 'note', id: String(n.id), day: n.day, timeMs: n.createdMs, conversationStartMs: n.conversationStartMs,
            speakerLabel: null, title: '速记', snippet: n.text })
        }
        for (const t of allTodos(db, rows)) {
          if (t.day >= from) add({ kind: 'todo', id: t.id, day: t.day, timeMs: t.timeMs ?? t.conversationStartMs ?? 0,
            conversationStartMs: t.conversationStartMs, speakerLabel: null, title: t.owner, snippet: t.task })
        }
      }
      const speech = segments(db, `day >= ? AND (instr(lower(text),?) OR instr(lower(translatedText),?))
        AND (? = '' OR instr(lower(speakerLabel),lower(?)) OR speakerId = ?)`,
        [from, q, q, speaker, speaker, speaker], 'ORDER BY startMs DESC LIMIT ' + size)
      for (const s of speech) {
        const summary = rows.findLast(r => r.day === s.day && r.conversationStartMS <= s.startMs && r.conversationEndMS >= s.startMs)
        add({ kind: 'segment', id: String(s.id), day: s.day, timeMs: s.startMs, conversationStartMs: summary?.conversationStartMS ?? null,
          speakerLabel: s.speakerLabel, title: summary?.title ?? '', snippet: [s.text, s.translatedText].filter(Boolean).join('\n') })
      }
      return hits.sort((a, b) => b.timeMs - a.timeMs).slice(0, size)
    })
  }

  listTodos(includeDone = false, limit = 100) {
    return this.access(db => allTodos(db).filter(t => includeDone || !t.isDone).slice(0, bound(limit, 100, 1000)))
  }

  addManualTodo(task: string, owner = '我', day = dayKey(), conversationStartMs?: number, sourceTitle?: string) {
    if (!task.trim()) throw new Error('待办内容不能为空')
    if (!/^\d{4}-\d{2}-\d{2}$/.test(day) || !Number.isFinite(Date.parse(day)) ||
        new Date(day).toISOString().slice(0, 10) !== day) throw new Error('待办日期无效')
    return this.access(db => {
      const group = manualGroups(db, true)[0] ?? { key: 'manual_todos', items: [] }
      const created = Date.now()
      const item = {
        id: randomUUID(), task: task.trim(), owner: owner.trim() || '我', day, isDone: false,
        createdMS: created, createdMs: created, conversationStartMS: conversationStartMs, conversationStartMs, sourceTitle,
      }
      group.items.push(item)
      db.prepare('INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value')
        .run(group.key!, JSON.stringify(group.items))
      return todo(group, item, group.items.length - 1)!
    }, true)
  }

  toggleTodo(id: string, source: Source, isDone: boolean): EarpieceToggleTodoResponse {
    if (typeof isDone !== 'boolean') throw new Error('必须指定 isDone')
    return { id, isDone, updated: this.changeTodo(id, source, isDone) }
  }

  deleteTodo(id: string, source: Source) {
    return this.changeTodo(id, source)
  }

  private changeTodo(id: string, source: Source, isDone?: boolean) {
    if (!id || (source !== 'manual' && source !== 'ai')) throw new Error('待办来源或 ID 无效')
    return this.access(db => {
      const groups: TodoGroup[] = source === 'manual' ? manualGroups(db, true) :
        summaries(db).map(summary => ({ summary, items: array(summary.actionItemsJSON, true) }))
      const matches = groups.flatMap(group => group.items.flatMap((value, index) => {
        const item = todo(group, value, index)
        return item?.id === id ? [{ group, index, item, value }] : []
      }))
      if (matches.length > 1) throw new Error('待办 ID 重复，已取消写入')
      if (!matches[0]) return false
      const { group, index, item, value } = matches[0]
      if (isDone === undefined) group.items.splice(index, 1)
      else group.items[index] = { ...(record(value) ? value : { task: item.task }), id, isDone }
      const json = JSON.stringify(group.items)
      const s = group.summary
      if (!s) {
        db.prepare('UPDATE meta SET value=? WHERE key=?').run(json, group.key!)
      } else {
        const dismissed = array(s.dismissedTasksJSON, true)
        if (isDone === undefined && !dismissed.includes(item.task)) dismissed.push(item.task)
        db.prepare(`UPDATE conversation_summaries SET actionItemsJSON=?, dismissedTasksJSON=?, updatedMS=?
          WHERE day=? AND conversationStartMS=?`).run(json, JSON.stringify(dismissed), Date.now(), s.day, s.conversationStartMS)
      }
      return true
    }, true)
  }
}
