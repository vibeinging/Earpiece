import { useEffect, useRef, useState, type ComponentType, type ReactNode } from 'react'
import { EARPIECE_HOMEPAGE_URL, EARPIECE_RELEASE_URL } from '../types.ts'
import type {
  EarpieceMeetingDetail as Detail, EarpieceMeetingSummaryItem as Meeting, EarpieceSearchHit as Hit,
  EarpieceTodoItem as Todo, EarpieceTranscriptSegment as Segment,
} from '../types.ts'
import { EarpieceRecorderBar, useRecorderControl } from './EarpieceFooterAction.tsx'
import { useOverview } from './EarpieceHeaderAction.tsx'
import { PlaybackCapsule, type PlaybackRequest } from './PlaybackCapsule.tsx'
import {
  formatLivePrompt, formatMeetingMarkdown, formatMeetingPrompt, formatQuotesPrompt, formatSummarizePrompt, formatTodoPrompt,
  meetingRef, plainSummaryPreview, speakerClassKey, taskLine, type ComposeMeetingRef,
} from './compose.ts'
import type { EarpieceKey } from './locales.ts'
import type { EarpieceClient } from './rpc-client.ts'
import css from './EarpieceStudio.module.css'
import style from './EarpieceWorkbench.module.css'

type Translate = (key: EarpieceKey) => string
type Page = 'records' | 'chat' | 'todos'
type Focus = ComposeMeetingRef | 'live' | null
type Reference = { sessionId: string, release(): void }
type Selector<T> = <R>(select: (state: T) => R) => R
export interface EarpieceWorkbenchProps {
  t: Translate
  client: EarpieceClient
  sessions?: {
    create(input: { workspaceId: string }): Promise<string>
    retain(id: string, options: { source: string }): Reference
  } | undefined
  uiWorkspace?: { startSession(workspace: undefined, options: { prompt: string, whenDraftExists: 'append' }): void } | undefined
  SessionProvider?: ComponentType<{ session: Reference, children: ReactNode }>
  renderSlot?: (name: string, args: Record<string, never>) => ReactNode
  useWorkspaces?: Selector<{ activeWorkspaceId?: string, items: { workspaceId: string, createdAt?: string, sessionIds?: string[] }[] }>
  useSessions?: Selector<{ byId: Record<string, { updatedAt?: number }> }>
  clearPendingPrompt?: () => void
  publishPrompt?: (text: string, autoSubmit?: boolean) => void
  startSession?: (prompt: string) => void
}

const clock = new Intl.DateTimeFormat('en-GB', { timeStyle: 'short' })
const stamp = new Intl.DateTimeFormat('en-GB', { timeStyle: 'medium' })
const dayKey = (date: Date) => new Intl.DateTimeFormat('sv-SE').format(date)
const dateOf = (day: string) => new Date(day + 'T12:00:00')
const filters = ['filterPending', 'filterAll', 'filterDone'] as const
const starters = ['quickSummary', 'quickTodos', 'quickCode'] as const
const nav = { records: 'navRecords', chat: 'navChat', todos: 'navTodos' } as const
const paths = {
  records: 'M3 10v4m4-8v12m5-15v18m5-15v12m4-8v4',
  chat: 'M4 4h16v13H9l-5 4zM8 9h8M8 13h5',
  todos: 'M3 6l2 2 3-4M12 6h9M3 16l2 2 3-4M12 16h9',
  search: 'M17 10a7 7 0 1 1-14 0 7 7 0 1 1 14 0m-2 5 6 6',
  copy: 'M8 8h12v13H8zM5 16H3V3h12v2',
  spark: 'M10 4Q10 12 2 13Q10 14 10 22Q11 14 19 13Q11 12 10 4ZM19 2v6m-3-3h6',
}

function Icon({ name }: { name: keyof typeof paths }) {
  return <svg aria-hidden="true" width="16" height="16" viewBox="0 0 24 24" fill="none"
    stroke="currentColor" strokeWidth="1.7" strokeLinejoin="round" strokeLinecap="round"><path d={paths[name]} /></svg>
}

function duration(m: Meeting, full = false) {
  const seconds = Math.max(0, Math.floor((m.conversationEndMs - m.conversationStartMs) / 1000))
  const hours = Math.floor(seconds / 3600)
  const pad = (n: number) => String(n).padStart(2, '0')
  return (full || hours ? hours + ':' : '') + pad(Math.floor(seconds / 60) % 60) + ':' + pad(seconds % 60)
}

function Speaker({ name }: { name: string }) {
  return <span className={css.speaker} data-tone={speakerClassKey(name)}>{name}</span>
}

function Copy({ t, text, list = false }: { t: Translate, text: string, list?: boolean }) {
  const [status, setStatus] = useState<'copied' | 'copyError'>()
  useEffect(() => {
    if (!status) return
    const timer = window.setTimeout(() => setStatus(undefined), 1800)
    return () => window.clearTimeout(timer)
  }, [status])
  async function copy() {
    try {
      await navigator.clipboard.writeText(text)
      setStatus('copied')
    } catch {
      setStatus('copyError')
    }
  }
  return <button className={css.pill} onClick={copy}><Icon name="copy"/>{t(status ?? (list ? 'copyTodos' : 'copy'))}</button>
}

function Search({ t, client, close, select }: {
  t: Translate, client: EarpieceClient, close(): void, select(hit: Hit): void
}) {
  const [query, setQuery] = useState('')
  const [results, setResults] = useState<readonly (Hit | string)[]>()
  const [failed, setFailed] = useState(false)
  const dialog = useRef<HTMLDialogElement>(null)
  useEffect(() => {
    const node = dialog.current!
    node.showModal?.()
    return () => node.close?.()
  }, [])
  useEffect(() => {
    setResults(undefined)
    setFailed(false)
    if (!query.trim()) return
    let active = true
    const timer = window.setTimeout(async () => {
      const result = await client('search', { query: query.trim() })
      if (!active) return
      setFailed(!result.ok)
      setResults(result.data)
    }, 160)
    return () => {
      active = false
      window.clearTimeout(timer)
    }
  }, [query])
  return <dialog ref={dialog} className={css.modal} aria-label={t('searchAll')} onCancel={close}
    onClick={e => { if (e.target === e.currentTarget) close() }} open={typeof HTMLDialogElement.prototype.showModal !== 'function'}>
    <div className={css.search}><Icon name="search"/>
      <input autoFocus type="search" placeholder={t('searchAll')} value={query} onChange={e => setQuery(e.target.value)}
        onKeyDown={e => {
          const first = results?.[0]
          if (e.key === 'Enter' && !e.nativeEvent.isComposing && first && typeof first !== 'string') select(first)
        }}/>
      <button onClick={close} aria-label={t('close')}>×</button>
    </div>
    <div className={css.results}>
      {failed && <p role="alert">{t('error')}</p>}
      {results?.length === 0 && <p>{t('noResults')}</p>}
      {results?.map(hit => typeof hit === 'string' ? <p key={hit}>{hit}</p> :
        <button key={hit.kind + hit.id} onClick={() => select(hit)}>
          <strong>{hit.title}</strong> <small>{hit.day}</small><span>{hit.snippet}</span>
        </button>)}
    </div>
  </dialog>
}

function EmbeddedChat({ sessions, SessionProvider, renderSlot, useWorkspaces, useSessions, t }: EarpieceWorkbenchProps) {
  const workspaces = useWorkspaces?.(state => state)
  const items = workspaces?.items
  const byId = useSessions?.(state => state.byId)
  let workspaceId = workspaces?.activeWorkspaceId
  if (!workspaceId) {
    let latest = -Infinity
    for (const item of items ?? []) {
      let updated = 0
      for (const id of item.sessionIds ?? []) updated = Math.max(updated, byId?.[id]?.updatedAt ?? 0)
      const time = updated || (item.createdAt ? Date.parse(item.createdAt) : 0)
      if (time > latest) {
        workspaceId = item.workspaceId
        latest = time
      }
    }
  }
  const [reference, setReference] = useState<Reference>()
  const [failed, setFailed] = useState(false)
  // Keep the chosen workspace stable when other sessions update the recent list.
  const [workspace, setWorkspace] = useState(workspaceId)
  useEffect(() => {
    if (!workspace && workspaceId) setWorkspace(workspaceId)
  }, [workspace, workspaceId])
  useEffect(() => {
    if (!sessions || !workspace) return
    let disposed = false
    let retained: Reference | undefined
    void Promise.resolve().then(async () => {
      if (disposed) return
      const id = await sessions.create({ workspaceId: workspace })
      if (disposed) return
      retained = sessions.retain(id, { source: 'earpiece' })
      setReference(retained)
    }).catch(() => { if (!disposed) setFailed(true) })
    return () => {
      disposed = true
      retained?.release()
    }
  }, [sessions, workspace])
  if (!reference || !SessionProvider || !renderSlot) return <p className={css.empty}>
    {t(failed || !workspaceId ? 'chatUnavailable' : 'chatStarting')}</p>
  return <SessionProvider session={reference}>{renderSlot('earpiece.chat.conversation', {})}</SessionProvider>
}

export function EarpieceWorkbench(props: EarpieceWorkbenchProps) {
  const { t, client, sessions, SessionProvider, renderSlot, publishPrompt, uiWorkspace, startSession } = props
  const [autoSummarizingKey, setAutoSummarizingKey] = useState<string>()
  const state = useOverview(client, autoSummarizingKey !== undefined)
  const { data, revision, refresh, writing, readError, writeError } = state
  const setup = useRecorderControl({ t, client, updateRecorder: state.updateRecorder })
  const [page, setPage] = useState<Page>('records')
  const [day, setDay] = useState<string>()
  const [selection, setSelection] = useState<number | 'live'>()
  const [query, setQuery] = useState('')
  const [searching, setSearching] = useState(false)
  const [filter, setFilter] = useState<typeof filters[number]>('filterPending')
  const [task, setTask] = useState('')
  const [noteText, setNoteText] = useState('')
  const [target, setTarget] = useState<Hit>()
  const [focus, setFocus] = useState<Focus>(null)
  const [chat, setChat] = useState(0)
  const [draft, setDraft] = useState('')
  const [request, setRequest] = useState<PlaybackRequest | null>(null)
  const [playError, setPlayError] = useState('')
  const [detail, setDetail] = useState<Detail>()
  const [failed, setFailed] = useState(false)
  const playback = useRef(0)
  const wasInCall = useRef(false)
  const postCallPending = useRef(false)
  const autoSummarized = useRef(new Set<string>())
  const today = dayKey(new Date())
  const meetings = data?.meetings ?? []
  const selectedDay = day ?? meetings[0]?.day ?? today
  const matching = meetings.filter(m => m.day === selectedDay && [m.title, m.summary, ...m.speakers, ...m.keyPoints]
    .some(text => text.toLowerCase().includes(query.trim().toLowerCase())))
  const filtering = query.trim().length > 0
  const substantive = filtering ? matching : matching.filter(m => !m.isNoiseSnippet)
  const snippets = filtering ? [] : matching.filter(m => m.isNoiseSnippet)
  const live = data?.live.isLive && (selection === 'live' || (!matching.length && selectedDay === today && !query && selection === undefined))
  const start = live ? undefined : typeof selection === 'number'
    ? selection : (substantive[0] ?? matching[0])?.conversationStartMs
  const current = detail?.meeting.day === selectedDay && detail.meeting.conversationStartMs === start ? detail : undefined
  const embedded = !!(sessions && SessionProvider && renderSlot)
  const date = (key: string) => dateOf(key).toLocaleDateString(t('today') === '今天' ? 'zh-CN' : 'en-US', { month: 'short', day: 'numeric' })

  useEffect(() => {
    const rec = data?.recorder
    const inCall = rec?.source === 'daemon' ? !!rec.activeMeetingName : !!data?.live.isLive
    if (inCall) {
      wasInCall.current = true
    } else if (wasInCall.current) {
      wasInCall.current = false
      postCallPending.current = true
    }
    if (autoSummarizingKey) {
      const done = meetings.some(m => `${m.day}:${m.conversationStartMs}` === autoSummarizingKey && !!m.summary)
      if (done) setAutoSummarizingKey(undefined)
    }
    if (!embedded || !publishPrompt || !data?.allowTodoWrites) return
    if (rec?.source !== 'daemon' || rec.externalAppRunning || (rec.pendingChunks ?? 0) > 0) return
    const recentEnd = rec.lastCallEndedAtMs != null && Date.now() - rec.lastCallEndedAtMs < 90_000
    if (!postCallPending.current && !recentEnd) return
    const candidate = meetings.find(m =>
      m.day === today && !m.summary && !m.keyPoints.length && !m.isNoiseSnippet
      && m.segmentCount >= 2 && Date.now() - m.conversationEndMs < 180_000,
    )
    if (!candidate) return
    const key = `${candidate.day}:${candidate.conversationStartMs}`
    if (autoSummarized.current.has(key)) return
    autoSummarized.current.add(key)
    postCallPending.current = false
    setAutoSummarizingKey(key)
    setFocus(candidate)
    setChat(v => v || 1)
    publishPrompt(formatSummarizePrompt(candidate, t('summarizeDraft')), true)
  }, [data, meetings, today, embedded, publishPrompt, autoSummarizingKey])

  useEffect(() => {
    if (!autoSummarizingKey) return
    const timer = window.setTimeout(() => setAutoSummarizingKey(undefined), 90_000)
    return () => window.clearTimeout(timer)
  }, [autoSummarizingKey])

  useEffect(() => {
    function shortcut(e: KeyboardEvent) {
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
        e.preventDefault()
        e.stopPropagation()
        setSearching(true)
      } else if (e.key === 'Escape') setSearching(false)
    }
    document.addEventListener('keydown', shortcut, true)
    return () => document.removeEventListener('keydown', shortcut, true)
  }, [])

  useEffect(() => {
    if (start === undefined || page !== 'records') return
    let active = true
    setFailed(false)
    void client('meeting', { day: selectedDay, conversationStartMs: start }).then(result => {
      if (!active) return
      setDetail(result.data)
      setFailed(!result.ok || !result.data)
    })
    return () => { active = false }
  }, [client, selectedDay, start, revision, page])

  const retry = <button className={css.pill} onClick={() => { setPlayError(''); refresh() }}>{t('refresh')}</button>
  if (!data?.installed && !data?.recorder.controllable) return <div className={css.studio}><div className={css.empty}>
    {data ? <>
      <h2>{t('missing')}</h2><p>{t('standaloneGuide')}</p>
      <div><button className={css.primary} disabled={setup.busy} onClick={() => setup.control({ action: 'install_daemon' })}>
        {t(setup.busy ? 'installingEngine' : 'installEngine')}
      </button></div>
      {setup.error && <p role="alert" className={css.alert}>{setup.error}</p>}
      <a href={EARPIECE_RELEASE_URL} target="_blank" rel="noreferrer">{t('download')}</a>
      <a href={EARPIECE_HOMEPAGE_URL} target="_blank" rel="noreferrer">{t('homepage')}</a>{retry}
    </> : readError ? <>{t('error')} {retry}</> : t('loading')}
  </div></div>

  const { controllable, externalAppRunning, micPermission, modelStatus, modelProgress } = data.recorder
  const denied = micPermission === 'denied'
  const needsAccess = denied || micPermission === 'undetermined'
  const needsModel = modelStatus === 'missing' || modelStatus === 'error'
  const downloading = modelStatus === 'downloading'
  const days = new Map<string, number>([[today, 0]])
  for (const m of meetings) days.set(m.day, (days.get(m.day) ?? 0) + m.conversationEndMs - m.conversationStartMs)
  const todos = data.todos.filter(todo => filter === 'filterAll' || todo.isDone === (filter === 'filterDone'))
  const readonly = !data.allowTodoWrites
  const disabled = readonly || writing

  function openDay(key: string, id?: number | 'live') {
    setPage('records')
    setDay(key)
    setSelection(id)
    setTarget(undefined)
    setQuery('')
  }
  function step(delta: number) {
    const value = dateOf(selectedDay)
    value.setDate(value.getDate() + delta)
    openDay(dayKey(value))
  }
  function select(hit: Hit) {
    setSearching(false)
    if (hit.kind === 'todo') {
      setPage('todos')
      setFilter('filterAll')
    } else openDay(hit.day, hit.conversationStartMs ?? undefined)
    setTarget(hit)
  }
  function ask(context: Focus, text: string, submit = false) {
    setFocus(context)
    setPage('chat')
    setChat(value => value || 1)
    if (embedded) publishPrompt?.(text, submit)
    else setDraft(text)
  }
  function play(segment: Segment, segments: readonly Segment[]) {
    setPlayError('')
    setRequest({ segment, seq: ++playback.current, segments })
  }
  async function jump(todo: Todo, source?: Detail) {
    if (todo.conversationStartMs === null) return
    const seq = ++playback.current
    const detail = source ?? (await client('meeting', { day: todo.day, conversationStartMs: todo.conversationStartMs })).data
    if (seq !== playback.current) return
    const segments = detail?.segments ?? []
    const segment = segments.find(s => s.id === todo.segmentId)
      ?? segments.find(s => todo.timeMs !== null && s.startMs <= todo.timeMs && todo.timeMs < s.endMs)
    if (segment) play(segment, segments)
    else setPlayError(t('playError'))
  }

  function todoRow(todo: Todo, source?: Detail) {
    const { day, conversationStartMs, sourceTitle, isDone } = todo
    const ref = source?.meeting ?? (conversationStartMs === null ? undefined :
      { day, conversationStartMs, title: sourceTitle || t('navRecords') })
    const highlighted = !source && target?.kind === 'todo' && target.id === todo.id
    const time = todo.timeMs ?? source?.segments.find(s => s.id === todo.segmentId)?.startMs
    return <div className={css.todo} key={todo.source + todo.id} data-done={isDone} data-hit={highlighted}
      ref={highlighted ? reveal : undefined}>
      <input type="checkbox" aria-label={todo.task} checked={isDone} disabled={disabled} onChange={() => state.toggle(todo)}/>
      <Speaker name={todo.owner || t('me')}/>
      <div className={css.task}><span>{todo.task}</span>
        {!source && <small>{date(day)}{ref && <> · <button onClick={() => openDay(day, ref.conversationStartMs)}>{ref.title} ›</button></>}</small>}
      </div>
      <button className={css.quiet} onClick={() => ask(ref ?? null, formatTodoPrompt(todo, ref, t('todoDraft')))}>
        <Icon name="spark"/>{t('askAi')}</button>
      {ref && time != null && <button className={css.jump} onClick={() => jump(todo, source)}>▶ {stamp.format(time)}</button>}
      {!source && <button className={css.closeBtn} aria-label={t('deleteTodo')} disabled={disabled} onClick={() => state.remove(todo)}>×</button>}
    </div>
  }

  function documentView(detail: Detail) {
    const { meeting: m, segments, notes, todos, truncated } = detail
    return <article className={css.document} key={m.conversationStartMs}>
      <header className={css.hero}>
        <div><h1>{m.title}</h1><small>{clock.format(m.conversationStartMs)} – {clock.format(m.conversationEndMs)} · {duration(m, true)}</small></div>
        <button className={css.primary} onClick={() => ask(m, formatMeetingPrompt(m, t('meetingDraft')))}><Icon name="spark"/>{t('askAi')}</button>
        <Copy t={t} text={formatMeetingMarkdown(m, todos)}/>
      </header>
      <section className={css.minutes}>
        <div className={css.minutesHead}>
          <strong><Icon name="spark"/>{t('aiMinutes')}</strong>
          {(m.summary || m.keyPoints.length > 0) && <div className={css.minutesActions}>
            <button className={css.quiet} onClick={() => ask(m, formatSummarizePrompt(m, t('summarizeDraft')), true)}>
              {t('regenerateMinutes')}
            </button>
            {!readonly && <button className={css.closeBtn} aria-label={t('deleteMinutes')} title={t('deleteMinutes')}
              disabled={disabled} onClick={() => void state.deleteSummary(m.day, m.conversationStartMs)}>×</button>}
          </div>}
        </div>
        {autoSummarizingKey === `${m.day}:${m.conversationStartMs}` && <div className={css.autoBanner}>
          <span>{t('autoSummarizing')}</span>
          <button className={css.quiet} onClick={() => setPage('chat')}>{t('viewProgress')}</button>
        </div>}
        {!m.summary && !m.keyPoints.length && !todos.length && autoSummarizingKey !== `${m.day}:${m.conversationStartMs}` && <>
          <p>{t('noMinutesYet')}</p>
          <button className={css.primary} onClick={() => ask(m, formatSummarizePrompt(m, t('summarizeDraft')), true)}>
            {t('generateMinutes')}
          </button>
        </>}
        <MinutesBody summary={m.summary} keyPoints={m.keyPoints}/>
        {!!todos.length && <div className={css.inlineTodos}>{todos.map(todo => todoRow(todo, detail))}</div>}
      </section>
      {(notes.length > 0 || !readonly) && <section className={css.notesSection}>
        <h3>{t('notes')}</h3>
        {notes.map(note => <div className={css.noteRow} key={note.id}
          ref={target?.kind === 'note' && target.id === String(note.id) ? reveal : undefined}>
          <span>{note.text}</span>
          {!readonly && <button className={css.closeBtn} aria-label={t('deleteNote')} disabled={disabled}
            onClick={() => void state.deleteNote(note.id)}>×</button>}
        </div>)}
        {!readonly && <input className={css.noteInput} placeholder={t('addNotePlaceholder')} disabled={disabled}
          value={noteText} onChange={e => setNoteText(e.target.value)}
          onKeyDown={async e => {
            if (e.key !== 'Enter' || e.nativeEvent.isComposing || !noteText.trim()) return
            if (await state.addNote(noteText.trim(), m.day, m.conversationStartMs)) setNoteText('')
          }}/>}
      </section>}
      <details open key={target?.id}>
        <summary>{t('transcript')} · {segments.length} {t('sentences')} <small>{t('clickToPlay')}</small></summary>
        {segments.map(segment => {
          const hit = target?.kind === 'segment' && target.id === String(segment.id)
          return <div className={css.line} key={segment.id} data-hit={hit} ref={hit ? reveal : undefined}>
            <button className={css.speech} onClick={() => play(segment, segments)}>
              <time>{stamp.format(segment.startMs)}</time><Speaker name={segment.speakerLabel || t('peer')}/>
              <span>{segment.text}{segment.translatedText && <small>{segment.translatedText}</small>}</span>
            </button>
            <button className={css.quiet} aria-label={t('askLine')} onClick={() =>
              ask(m, t('safety') + '\n\n' + formatQuotesPrompt(m, [segment]))}><Icon name="spark"/>{t('askAi')}</button>
          </div>
        })}
        {truncated && <p>{t('truncated')}</p>}
      </details>
    </article>
  }

  const context = focus === 'live' ? t('liveDraft')
    : focus ? meetingRef(focus) : ''
  const link = (value: Focus) => {
    setFocus(value)
    const text = value === 'live' ? t('liveDraft') : value ? formatMeetingPrompt(value, t('meetingDraft')) : ''
    if (embedded) publishPrompt?.(text)
    else setDraft(text)
  }

  return <div className={css.studio}>
    <aside className={css.sidebar}>
      <EarpieceRecorderBar t={t} data={data} client={client} updateRecorder={state.updateRecorder}/>
      <button className={css.search} onClick={() => setSearching(true)}><Icon name="search"/>{t('searchAll')}<kbd>⌘K</kbd></button>
      <nav>{(Object.keys(nav) as Page[]).map(key => <button key={key} aria-current={page === key}
        onClick={() => {
          if (page === 'chat' && key !== 'chat') refresh()
          setPage(key)
          if (key === 'chat') setChat(value => value || 1)
        }}>
        <Icon name={key}/>{t(nav[key])}
        {key === 'todos' && data.pendingTodoCount > 0 && <b>{data.pendingTodoCount}</b>}
      </button>)}</nav>
      <h4>{t('recentDays')}</h4>
      {[...days.keys()].sort().reverse().map(key =>
        <button className={css.day} key={key} aria-current={page === 'records' && key === selectedDay}
          onClick={() => openDay(key)}>
          {key === today ? t('today') : date(key)} <small>· {Math.floor(days.get(key)! / 60000)}m</small>
        </button>)}
    </aside>
    <main className={style.main}>
      {controllable && !externalAppRunning && (needsAccess || needsModel || downloading) &&
        <div className={css.readiness}>
          {needsAccess && <div>
            <span>{t(denied ? 'micDenied' : 'needMicPermission')}</span>
            <button className={css.primary} disabled={setup.busy} onClick={() => setup.control(denied
              ? { action: 'authorize', openSettings: true }
              : { action: 'authorize', includeSystemAudio: true })}>
              {t(denied ? 'openSettings' : 'grantPermission')}
            </button>
          </div>}
          {needsModel && <div>
            <span>{t('needModel')}</span>
            <button className={css.primary} disabled={setup.busy} onClick={() => setup.control({ action: 'install_model' })}>
              {t('downloadModel')}
            </button>
          </div>}
          {downloading && <div>
            <span>{t('downloadingModel')}</span>
            {modelProgress != null && <b>{Math.round(modelProgress * 100)}%</b>}
            <progress aria-label={t('downloadingModel')} max={1} value={modelProgress ?? undefined}/>
          </div>}
          {setup.error && <div role="alert">{setup.error}</div>}
        </div>}
      {(readError || writeError || playError) && <div role="alert" className={css.alert}>
        {playError || t(writeError ? 'writeError' : 'error')} {retry}
        {playError && <button onClick={() => setPlayError('')}>×</button>}
      </div>}
      {page === 'records' && <div className={style.records}>
        <section className={css.stream}>
          <header>
            <h2>{selectedDay === today && t('today') + ' · '}{date(selectedDay)}</h2>
            <button aria-label={t('prevDay')} onClick={() => step(-1)}>‹</button>
            <button aria-label={t('nextDay')} onClick={() => step(1)}>›</button>
          </header>
          <small>{(substantive.length || matching.length)} {t('recordsCount')}</small>
          <label className={css.search}><Icon name="search"/>
            <input type="search" placeholder={t('filterDay')} value={query}
              onChange={e => { setQuery(e.target.value); setSelection(undefined) }}/>
          </label>
          {data.live.isLive && <button className={css.liveCard} aria-current={!!live} onClick={() => openDay(today, 'live')}>
            <strong>{t('liveCardTitle')}</strong>
            <span>{data.live.utterances.slice(-2).map(line => line.text).join(' ') || t('liveCardHint')}</span>
          </button>}
          {substantive.map(m => <button className={css.card} key={m.conversationStartMs} aria-current={m.conversationStartMs === start}
            onClick={() => { setSelection(m.conversationStartMs); setTarget(undefined) }}>
            <div><strong>{m.title}</strong><time>{duration(m)}</time></div>
            <time>{clock.format(m.conversationStartMs)}</time>
            {m.pendingTodoCount > 0 && <b>{m.pendingTodoCount} {t('todoUnit')}</b>}
            <span>{plainSummaryPreview(m.summary, m.keyPoints)}</span>
          </button>)}
          {snippets.length > 0 && <details className={css.snippets} open={snippets.some(s => s.conversationStartMs === start)}>
            <summary>{t('noiseSnippets')} · {snippets.length}</summary>
            {snippets.map(m => <button className={css.card} key={m.conversationStartMs} aria-current={m.conversationStartMs === start}
              onClick={() => { setSelection(m.conversationStartMs); setTarget(undefined) }}>
              <div><strong>{m.title}</strong><time>{duration(m)}</time></div>
              <time>{clock.format(m.conversationStartMs)}</time>
              <span>{plainSummaryPreview(m.summary, m.keyPoints)}</span>
            </button>)}
          </details>}
        </section>
        <section className={css.canvas} key={String(start)}>
          {autoSummarizingKey && (!current || autoSummarizingKey !== `${current.meeting.day}:${current.meeting.conversationStartMs}`) && <div className={css.autoBanner}>
            <span>{t('autoSummarizing')}</span>
            <button className={css.quiet} onClick={() => setPage('chat')}>{t('viewProgress')}</button>
          </div>}
          {live ? <article className={css.document}>
            <header className={css.hero}><h1>{t('liveCardTitle')}</h1>
              <button className={css.primary} onClick={() => ask('live', formatLivePrompt(data.live.utterances.slice(-10), t('liveDraft') + '\n' + t('safety')))}>
                <Icon name="spark"/>{t('askAi')}</button></header>
            {!readonly && <input className={css.noteInput} placeholder={t('addNotePlaceholder')} disabled={disabled}
              value={noteText} onChange={e => setNoteText(e.target.value)}
              onKeyDown={async e => {
                if (e.key !== 'Enter' || e.nativeEvent.isComposing || !noteText.trim()) return
                if (await state.addNote(noteText.trim(), today, null)) setNoteText('')
              }}/>}
            {!data.live.utterances.length && t('emptyLive')}
            {data.live.utterances.map((line, i) => <div className={css.speech} key={i}>
              <time>{stamp.format(line.startMs)}</time><Speaker name={line.speakerLabel || t(line.track === 'me' ? 'me' : 'peer')}/>
              <span>{line.text}<small>{line.translatedText}</small></span>
            </div>)}
          </article> : current ? documentView(current) : <div className={css.empty}>
            {start === undefined ? t(query ? 'noResults' : 'emptyMeetings') : failed ? <>{t('error')} {retry}</> : t('loading')}
          </div>}
        </section>
      </div>}
      {page === 'todos' && <section className={css.todoPage}>
        <header className={css.hero}>
          <div><h1>{t('todoTitle')}</h1><b>{data.pendingTodoCount} {t('todoPendingBadge')}</b>
            <small>{t('todoSubtitle')}</small></div>
          <div className={css.filters}>{filters.map(key =>
            <button key={key} aria-pressed={key === filter} onClick={() => setFilter(key)}>{t(key)}</button>)}</div>
          <Copy t={t} text={todos.map(taskLine).join('\n')} list/>
        </header>
        {readonly ? <p>{t('readonly')}</p> : <label className={css.add}>
          <span>+</span>
          <input placeholder={t('addTodoPlaceholder')} disabled={disabled} value={task} onChange={e => setTask(e.target.value)}
            onKeyDown={async e => {
              if (e.key !== 'Enter' || e.nativeEvent.isComposing || !task.trim()) return
              if (await state.add(task.trim())) {
                setTask('')
                if (filter === 'filterDone') setFilter('filterPending')
              }
            }}/>
        </label>}
        {todos.length ? <div className={css.todoList}>{todos.map(todo => todoRow(todo))}</div>
          : <p className={css.empty}>{t('emptyTodos')}</p>}
      </section>}
      {page === 'chat' && <header className={css.context}>
        {focus ? <button className={css.focus} onClick={() => link(null)}>
          <span>🎙 {focus === 'live' ? t('liveCardTitle') : date(focus.day) + ' · ' + focus.title}</span> ×</button>
          : <label className={css.focus}>🎙 <span>{t('linkMeeting')}</span> ⌄
            <select aria-label={t('linkMeeting')} value="" onChange={e => {
              const value = e.target.value
              link(value === 'live' ? 'live' : meetings.find(m => String(m.conversationStartMs) === value) ?? null)
            }}>
              <option disabled value="">{t('linkMeeting')}</option>
              {data.live.isLive && <option value="live">{t('liveCardTitle')}</option>}
              {meetings.map(m => <option key={m.conversationStartMs} value={m.conversationStartMs}>{date(m.day)} · {m.title}</option>)}
            </select>
          </label>}
        {focus && starters.map(key => <button className={css.pill} key={key}
          onClick={() => ask(focus, t(key) + '\n\n' + context, true)}>{t(key)}</button>)}
        <button className={css.primary} aria-label={t('newChat')} onClick={() => {
          props.clearPendingPrompt?.()
          setChat(value => value + 1)
          setDraft('')
          setFocus(null)
        }}>＋ {t('newChat')}</button>
      </header>}
      {chat > 0 && embedded && <div className={style.chat} hidden={page !== 'chat'}>
        <EmbeddedChat key={chat} {...props}/>
      </div>}
      {page === 'chat' && !embedded && <div className={css.fallback}>
        <p>{t('chatUnavailable')}</p>
        <textarea value={draft} onChange={e => setDraft(e.target.value)} aria-label={t('askAi')}/>
        <button className={css.primary} disabled={!draft.trim() || !(startSession || uiWorkspace)} onClick={() => {
          if (startSession) startSession(draft)
          else uiWorkspace?.startSession(undefined, { prompt: draft, whenDraftExists: 'append' })
          setDraft('')
        }}>{t('send')}</button>
      </div>}
      <PlaybackCapsule t={t} request={request} onError={setPlayError} onClose={() => {
        playback.current++
        setRequest(null)
        setPlayError('')
      }} onNext={play}/>
    </main>
    {searching && <Search t={t} client={client} close={() => setSearching(false)} select={select}/>}
  </div>
}

function renderInlineBold(text: string): ReactNode[] {
  return text.split(/(\*\*[^*]+\*\*)/g).filter(Boolean).map((part, i) =>
    part.startsWith('**') && part.endsWith('**') && part.length > 4
      ? <strong key={i}>{part.slice(2, -2)}</strong>
      : part,
  )
}

function MinutesBody({ summary, keyPoints }: { summary: string, keyPoints: readonly string[] }) {
  const clean = summary.trim()
  const structured = /(?:^|\n)(?:#{2,4}\s+|-\s+)/.test(clean)
  if (!structured) {
    return <>
      {clean && <p>{clean}</p>}
      {!!keyPoints.length && <ul>{keyPoints.map((point, i) => <li key={i}>{renderInlineBold(point)}</li>)}</ul>}
    </>
  }

  type ListEntry = { text: string, children: string[] }
  type Block = { kind: 'heading', text: string } | { kind: 'paragraph', text: string } | { kind: 'list', items: ListEntry[] }
  const blocks: Block[] = []
  let activeList: ListEntry[] | null = null

  const flushList = () => {
    if (activeList && activeList.length) blocks.push({ kind: 'list', items: activeList })
    activeList = null
  }

  for (const raw of clean.replace(/\r\n/g, '\n').split('\n')) {
    const trimmed = raw.trim()
    if (!trimmed) {
      flushList()
      continue
    }
    const heading = trimmed.match(/^#{2,4}\s+(.+)$/)
    if (heading) {
      flushList()
      blocks.push({ kind: 'heading', text: heading[1]!.replace(/[：:]\s*$/, '') })
      continue
    }
    const item = raw.match(/^(\s*)(?:[-*•◦]|\d+[.)])\s+(.+)$/)
    if (item) {
      const indent = item[1]!.replace(/\t/g, '  ').length
      const text = item[2]!.trim()
      if (!activeList) activeList = []
      if (indent >= 2 && activeList.length > 0) activeList[activeList.length - 1]!.children.push(text)
      else activeList.push({ text, children: [] })
      continue
    }
    flushList()
    blocks.push({ kind: 'paragraph', text: trimmed })
  }
  flushList()

  return <div className={css.minutesBody}>
    {blocks.map((block, idx) => {
      if (block.kind === 'heading') return <h4 key={idx}>{block.text}</h4>
      if (block.kind === 'paragraph') return <p key={idx}>{renderInlineBold(block.text)}</p>
      return <ul key={idx}>
        {block.items.map((entry, i) => <li key={i}>
          {renderInlineBold(entry.text)}
          {!!entry.children.length && <ul>{entry.children.map((child, j) => <li key={j}>{renderInlineBold(child)}</li>)}</ul>}
        </li>)}
      </ul>
    })}
  </div>
}

function reveal(node: HTMLElement | null) {
  node?.scrollIntoView?.({ block: 'center' })
}
