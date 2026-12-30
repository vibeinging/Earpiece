// @vitest-environment jsdom
import type { ComponentType, ReactNode } from 'react'
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react'
import { afterEach, expect, it, vi } from 'vitest'
import { apply, EARPIECE_PANEL_ID, EARPIECE_CHAT_SLOT, inject } from '../src/client/index.ts'
import css from '../src/client/EarpieceStudio.module.css'
import { PlaybackCapsule } from '../src/client/PlaybackCapsule.tsx'
import { en, zh } from '../src/client/locales.ts'
import { createEarpieceClient } from '../src/client/rpc-client.ts'
import {
  EARPIECE_HOMEPAGE_URL, EARPIECE_RELEASE_URL, type EarpieceOverviewResponse,
  type EarpieceTodoItem, type EarpieceSearchHit, type EarpieceRecorderActionRequest,
} from '../src/types.ts'

const start = new Date(2026, 11, 30, 10).getTime()
const meeting = {
  day: '2026-12-30', conversationStartMs: start, conversationEndMs: start + 222222,
  title: '版本评审', summary: '调整重试窗口', keyPoints: [], pendingTodoCount: 1,
  totalTodoCount: 2, segmentCount: 3, speakers: ['王总'], isDualTrack: true,
}
const todo = {
  id: 'item1', source: 'ai', owner: '开发', task: '验证重试时间', isDone: false,
  day: meeting.day, conversationStartMs: meeting.conversationStartMs,
  sourceTitle: meeting.title, timeMs: start + 4600, segmentId: 3,
} as const
const overview: EarpieceOverviewResponse = {
  recorder: { controllable: true, source: 'daemon', running: false, mode: 'meetingsOnly',
    mutedMic: false, micLevel: 0.3, systemLevel: 0.7, activeMeetingName: null },
  installed: true, allowTodoWrites: true, dataDir: null, dbPath: null, error: null,
  live: { isLive: false, updatedAtMs: start + 222222, recentCommittedCount: 0, utterances: [{
    text: '还是六秒吗？', translatedText: 'Still six seconds?', startMs: start + 2600,
    speakerLabel: '王总', isFinal: true, track: 'peer',
  }] },
  meetings: [meeting], todos: [todo], pendingTodoCount: 1, todayMeetingCount: 1,
}

afterEach(() => {
  cleanup()
  vi.restoreAllMocks()
  vi.useRealTimers()
  vi.unstubAllGlobals()
})

const previous = {
  ...meeting, title: '需求讨论', day: '2026-12-28', conversationStartMs: new Date(2026, 11, 28, 10).getTime(),
  conversationEndMs: new Date(2026, 11, 28, 11).getTime(), pendingTodoCount: 0, totalTodoCount: 0, segmentCount: 0,
}
const segments = ['定在下周', '无关原话', '先验收'].map((text, i) => ({
  id: i + 1, chunkId: 42 + i, offsetMs: 1250 + i * 1000, startMs: start + 2600 + i * 1000,
  endMs: start + 3600 + i * 1000, text, speakerLabel: '王总', translatedText: null,
}))

const hit: EarpieceSearchHit = {
  id: 'summary:1', day: previous.day, timeMs: previous.conversationStartMs,
  conversationStartMs: previous.conversationStartMs, kind: 'summary',
  title: previous.title, snippet: '确认交付范围', speakerLabel: null,
}
const completed: EarpieceTodoItem = { ...todo, id: 'item2', task: '已通知测试', isDone: true }
const todoHit: EarpieceSearchHit = {
  id: completed.id, day: completed.day, timeMs: completed.timeMs!, kind: 'todo',
  conversationStartMs: completed.conversationStartMs, title: meeting.title, snippet: completed.task, speakerLabel: null,
}
const t = (key: keyof typeof zh) => zh[key]
const selectFrom = <S,>(state: S) => (select: (value: S) => unknown) => select(state)

function registerPlugin(call: unknown, sessions?: unknown) {
  const register = vi.fn()
  const locale = vi.fn()
  const startSession = vi.fn()
  const services: Record<string, unknown> = { connection: { rpc: { call } }, sessions, uiWorkspace: { startSession } }
  const ctx = {
    effect: (fn: () => void) => fn(),
    get: (key: string) => services[key],
    locale: { register: locale, bind: () => t },
    slots: {
      inject(name: string, registerSlot: () => void) {
        registerSlot()
        expect(register.mock.lastCall?.[0].name).toBe(name)
      },
      register,
    },
  }
  apply(ctx as unknown as Parameters<typeof apply>[0])
  const slot = (name: string) => register.mock.calls.find(([options]) => options.name === name)?.[1] as ComponentType<Record<string, unknown>>
  return { slot, register, locale, startSession }
}

it('registers only the left panel, its main view and a single session-scoped chat', () => {
  const { register, locale } = registerPlugin(vi.fn())
  expect(inject).toEqual(['slots', 'locale'])
  expect(locale).toHaveBeenCalledWith('earpiece', { zh, en })
  expect(EARPIECE_PANEL_ID).toBe('earpiece')
  expect(EARPIECE_CHAT_SLOT).toBe('earpiece.chat.conversation')
  const options = new Map(register.mock.calls.map(([option]) => [option.name, option]))
  expect(register).toHaveBeenCalledTimes(3)
  expect([...options.keys()].sort()).toEqual([EARPIECE_CHAT_SLOT, 'main', 'sidebar.panellist'])
  for (const option of options.values()) expect(option.locale).toBe('earpiece')
  const panel = options.get('sidebar.panellist')
  expect(panel).toMatchObject({ id: EARPIECE_PANEL_ID, order: 15 })
  expect(panel.label()).toBe(zh.title)
  expect(options.get('main').key).toBe(panel.id)
  expect(options.get('main').children).toEqual({ [EARPIECE_CHAT_SLOT]: { kind: 'single', scope: 'session' } })
})

type Request = Partial<EarpieceRecorderActionRequest> & {
  day?: string, conversationStartMs?: number, includeDoneTodos?: boolean, query?: string,
  task?: string, id?: string, source?: string, isDone?: boolean,
}

function mount(overrides: Partial<EarpieceOverviewResponse> = {}, sessions?: unknown, props = {}) {
  vi.setSystemTime(new Date(2026, 11, 30, 12))
  let todos: readonly EarpieceTodoItem[] = overrides.todos ?? [todo, completed]
  const data = { ...overview, meetings: [meeting, previous], ...overrides }
  const call = vi.fn(async (_channel: string, method: string, req: Request) => {
    const matches = (item: EarpieceTodoItem) => item.source === req.source && item.id === req.id
    switch (method) {
      case 'overview': return { ok: true, value: { ok: true, data: {
        ...data, todos: todos.filter(item => req.includeDoneTodos || !item.isDone),
        pendingTodoCount: todos.filter(item => !item.isDone).length,
      } } }
      case 'meeting': {
        const selected = data.meetings.find(item => item.day === req.day && item.conversationStartMs === req.conversationStartMs)
        if (!selected) return { ok: false, error: 'Unknown meeting' }
        return { ok: true, data: {
          meeting: selected, segments: selected.segmentCount ? segments : [], notes: [], truncated: false,
          todos: todos.filter(item => item.conversationStartMs === selected.conversationStartMs),
        } }
      }
      case 'recorder/control':
        if (req.action === 'install_daemon') data.recorder = { ...overview.recorder, running: true }
        if (req.action === 'authorize') data.recorder = { ...data.recorder, micPermission: 'granted' }
        if (req.action === 'install_model') data.recorder = { ...data.recorder, modelStatus: 'downloading', modelProgress: 0 }
        data.recorder = {
          ...data.recorder, running: req.action === 'start' || (req.action !== 'stop' && data.recorder.running),
          mutedMic: req.muted ?? data.recorder.mutedMic, mode: req.mode ?? data.recorder.mode,
        }
        return { ok: true, data: data.recorder }
      case 'live': return { ok: true, data: data.live }
      case 'search': return { ok: true, data: [hit, todoHit].filter(item => req.query && item.snippet.includes(req.query)) }
      case 'todos/add': {
        const added: EarpieceTodoItem = {
          id: 'manual1', task: req.task!, source: 'manual', owner: '我', isDone: false,
          day: meeting.day, sourceTitle: null, conversationStartMs: null, segmentId: null, timeMs: null,
        }
        todos = [...todos, added]
        return { ok: true, data: added }
      }
      case 'todos/toggle':
        todos = todos.map(item => matches(item) ? { ...item, isDone: req.isDone! } : item)
        return { ok: true, data: { id: req.id, updated: true, isDone: req.isDone } }
      case 'todos/delete':
        todos = todos.filter(item => !matches(item))
        return { ok: true, data: { id: req.id, deleted: true } }
      default: throw new Error(method)
    }
  })
  const host = registerPlugin(call, sessions)
  const Main = host.slot('main')
  const renderSlot = vi.fn((name: string, args: Record<string, unknown>) => {
    const Child = host.slot(name)
    return <Child t={t} {...args} {...props} />
  })
  const view = render(<Main t={t} renderSlot={renderSlot} {...props} />)
  return { ...host, ...view, call, renderSlot, data }
}

const click = (name: string | RegExp) => fireEvent.click(screen.getByRole('button', { name }))

async function openTodos() {
  fireEvent.click(await screen.findByRole('button', { name: /^待办/ }))
  await screen.findByText(zh.todoTitle)
}

it('navigates between records, chat and todos and opens a todo’s source meeting', async () => {
  const { call } = mount()
  await screen.findByText('定在下周')
  screen.getByText(zh.recentDays)
  click(/12月28日/)
  await screen.findByRole('heading', { name: previous.title })
  expect(call).toHaveBeenCalledWith('/earpiece', 'meeting', { day: previous.day, conversationStartMs: previous.conversationStartMs })
  fireEvent.click(within(screen.getByRole('navigation')).getByRole('button', { name: zh.navChat }))
  await screen.findByRole('combobox', { name: zh.linkMeeting })
  click(zh.navRecords)
  await screen.findByRole('heading', { name: previous.title })
  await openTodos()
  fireEvent.click(screen.getByText(/版本评审/))
  await screen.findByText('定在下周')
  expect(screen.queryByText(zh.todoTitle)).toBeNull()
})

it('steps through adjacent calendar days including a day with no records', async () => {
  mount()
  await screen.findByText('定在下周')
  click(zh.prevDay)
  await screen.findByText(zh.emptyMeetings)
  click(zh.nextDay)
  await screen.findByText('定在下周')
})

it('filters pending, all and completed tasks and writes the AI task identity', async () => {
  const { call } = mount()
  await openTodos()
  screen.getByText(todo.task)
  expect(screen.queryByText(completed.task)).toBeNull()
  click(zh.filterAll)
  await screen.findByText(completed.task)
  screen.getByText(todo.task)
  click(zh.filterDone)
  screen.getByText(completed.task)
  expect(screen.queryByText(todo.task)).toBeNull()
  click(zh.filterPending)
  fireEvent.click(screen.getByRole('checkbox'))
  expect(call).toHaveBeenCalledWith('/earpiece', 'todos/toggle', { id: todo.id, source: todo.source, isDone: true })
  await screen.findByText(zh.emptyTodos)
  click(zh.filterDone)
  await screen.findByText(todo.task)
})

it('adds a manual task on Enter and deletes it by source and ID', async () => {
  const { call } = mount({ todos: [] })
  await openTodos()
  const field = screen.getByPlaceholderText(zh.addTodoPlaceholder)
  const task = '跟进验收'
  fireEvent.change(field, { target: { value: task } })
  fireEvent.keyDown(field, { key: 'Enter' })
  await screen.findByText(task)
  expect(call).toHaveBeenCalledWith('/earpiece', 'todos/add', { task })
  click(zh.deleteTodo)
  expect(call).toHaveBeenCalledWith('/earpiece', 'todos/delete', { id: 'manual1', source: 'manual' })
  await screen.findByText(zh.emptyTodos)
})

it.each(['metaKey', 'ctrlKey'])('opens global search with %s+K and follows a cross-day result', async modifier => {
  const { call } = mount()
  await screen.findByText('定在下周')
  fireEvent.keyDown(document, { key: 'k', [modifier]: true })
  const dialog = within(await screen.findByRole('dialog'))
  fireEvent.change(dialog.getByPlaceholderText(zh.searchAll), { target: { value: '交付' } })
  fireEvent.click(await dialog.findByText(hit.snippet))
  expect(call).toHaveBeenCalledWith('/earpiece', 'search', { query: '交付' })
  await screen.findByRole('heading', { name: previous.title })
  expect(screen.queryByRole('dialog')).toBeNull()
})

it('plays the clicked transcript line at its chunk offset without a quote checkbox', async () => {
  vi.spyOn(HTMLMediaElement.prototype, 'play').mockResolvedValue(undefined)
  vi.spyOn(HTMLMediaElement.prototype, 'pause').mockImplementation(() => {})
  const { container } = mount()
  const line = await screen.findByText('先验收')
  expect(within(line.closest('details')!).queryByRole('checkbox')).toBeNull()
  fireEvent.click(line)
  const audio = container.querySelector('audio')!
  expect(audio.getAttribute('src')).toBe('/earpiece/audio/44')
  expect(audio.currentTime).toBe(3.25)
})

const noEngine = { ...overview.recorder, controllable: false, source: 'none' } as const

it('offers both official links and refresh when no database is installed', async () => {
  const { call } = mount({ installed: false, meetings: [], recorder: noEngine })
  await screen.findByText(zh.missing)
  expect(screen.getByRole('link', { name: zh.download }).getAttribute('href')).toBe(EARPIECE_RELEASE_URL)
  expect(screen.getByRole('link', { name: zh.homepage }).getAttribute('href')).toBe(EARPIECE_HOMEPAGE_URL)
  const count = call.mock.calls.length
  click(zh.refresh)
  await waitFor(() => expect(call.mock.calls.length).toBeGreaterThan(count))
})

it('does not retry rejected todo writes over HTTP', async () => {
  const fetch = vi.fn()
  vi.stubGlobal('fetch', fetch)
  const call = vi.fn().mockResolvedValue({ ok: false, error: { message: '写入失败' } })
  const client = createEarpieceClient({ rpc: { call } })
  const error = { ok: false, error: '写入失败' }
  expect(await client('todos/add', { task: '确认时间' })).toEqual(error)
  expect(await client('todos/toggle', { id: todo.id, source: todo.source, isDone: true })).toEqual(error)
  expect(await client('todos/delete', { id: todo.id, source: todo.source })).toEqual(error)
  expect(call).toHaveBeenCalledTimes(3)
  expect(fetch).not.toHaveBeenCalled()
})

function chatRuntime() {
  const inputActions = { setDraft: vi.fn(), submit: vi.fn() }
  const renderSession = vi.fn(() => <div>DSH chat</div>)
  type Views = ComponentType<{ renderSlot: typeof renderSession }>
  const renderFactorySlot = vi.fn((_name: string, _props: unknown, { slots }: { slots: { views: Views } }) => {
    const Views = slots.views
    return <Views renderSlot={renderSession} />
  })
  const reference = { sessionId: 'chat-1', release: vi.fn() }
  const sessions = {
    create: vi.fn().mockResolvedValue(reference.sessionId),
    retain: vi.fn().mockReturnValue(reference),
  }
  const SessionProvider = vi.fn(({ session, children }: { session: typeof reference, children: ReactNode }) =>
    <section aria-label={session.sessionId}>{children}</section>)
  const props = {
    SessionProvider, sessionId: reference.sessionId, inputActions, renderFactorySlot,
    useSession: selectFrom({ blank: true, awaitingFirstTurn: false, running: false, promptAttempted: false, openState: 'open' }),
    useConversation: selectFrom({ activeTargets: new Set() }),
    useSessions: selectFrom({ byId: { [reference.sessionId]: { blank: true } } }),
    useWorkspaces: selectFrom({ items: [{ workspaceId: 'workspace-1' }] }),
  }
  return { props, sessions, reference, inputActions, renderSession, renderFactorySlot }
}

it('renders the embedded chat view while a session loads and becomes active', () => {
  const { slot } = registerPlugin(vi.fn())
  const Panel = slot(EARPIECE_CHAT_SLOT)
  const { props, renderFactorySlot, renderSession } = chatRuntime()
  const loading = { ...props, useSession: selectFrom({ blank: true, openState: 'loading' }), useSessions: selectFrom({ byId: {} }) }
  const { rerender } = render(<Panel {...loading} />)
  expect(renderFactorySlot).toHaveBeenLastCalledWith('conversation.content',
    { variant: 'embedded', phase: 'settling', hero: false }, expect.anything())
  rerender(<Panel {...props} useConversation={selectFrom({ activeTargets: new Set(['turn-1']) })} />)
  expect(renderFactorySlot).toHaveBeenLastCalledWith('conversation.content',
    { variant: 'embedded', phase: 'active', hero: false }, expect.anything())
  expect(renderSession).toHaveBeenCalledWith('conversation.session', { view: 'chat' })
})

it('hands a focused meeting to the embedded session once and delivers subsequent prompts', async () => {
  const { props, sessions, reference, inputActions, renderFactorySlot } = chatRuntime()
  const { renderSlot, unmount, startSession } = mount({}, sessions, props)
  await screen.findByText('定在下周')
  const header = screen.getByRole('heading', { name: meeting.title }).closest('header')!
  fireEvent.click(within(header).getByRole('button', { name: /问 AI/ }))
  await screen.findByText('DSH chat')
  within(screen.getByRole('region', { name: reference.sessionId })).getByText('DSH chat')
  expect(props.SessionProvider.mock.lastCall?.[0].session).toBe(reference)
  expect(renderSlot).toHaveBeenCalledWith(EARPIECE_CHAT_SLOT, {})
  expect(renderFactorySlot).toHaveBeenCalledWith('conversation.content',
    { variant: 'embedded', phase: 'hero', hero: true }, expect.anything())
  screen.getByText(/版本评审/)
  expect(inputActions.setDraft).toHaveBeenCalledOnce()
  const draft = inputActions.setDraft.mock.calls[0]![0]
  for (const part of [meeting.title, meeting.day, String(start)]) expect(draft).toContain(part)
  expect(sessions.create).toHaveBeenCalledWith({ workspaceId: 'workspace-1' })
  expect(sessions.retain).toHaveBeenCalledWith(reference.sessionId, { source: 'earpiece' })
  expect(inputActions.submit).not.toHaveBeenCalled()
  expect(startSession).not.toHaveBeenCalled()
  click(zh.quickTodos)
  expect(inputActions.setDraft).toHaveBeenCalledTimes(2)
  expect(inputActions.setDraft.mock.lastCall?.[0]).toContain(zh.quickTodos)
  expect(inputActions.submit).toHaveBeenCalledOnce()
  const next = { sessionId: 'chat-2', release: vi.fn() }
  sessions.create.mockResolvedValueOnce(next.sessionId)
  sessions.retain.mockReturnValueOnce(next)
  click(/新对话/)
  await screen.findByRole('region', { name: next.sessionId })
  expect(reference.release).toHaveBeenCalledOnce()
  expect(inputActions.setDraft).toHaveBeenCalledTimes(2)
  expect(next.release).not.toHaveBeenCalled()
  unmount()
  expect(next.release).toHaveBeenCalledOnce()
})

it('starts, changes mode, mutes and stops the local recorder', async () => {
  const { call } = mount({ meetings: [] })
  const modeGroup = await screen.findByRole('group', { name: zh.modeGroup })
  const meetingsBtn = within(modeGroup).getByRole('button', { name: zh.meetingsOnly, pressed: true })
  within(modeGroup).getByRole('button', { name: zh.continuous, pressed: false })
  fireEvent.click(meetingsBtn)
  expect(call.mock.calls.filter(([, method]) => method === 'recorder/control')).toEqual([])
  click(zh.start)
  await screen.findByText(zh.standbyListening)
  click(zh.continuous)
  await screen.findByText(zh.recordingNow)
  within(modeGroup).getByRole('button', { name: zh.continuous, pressed: true })
  within(modeGroup).getByRole('button', { name: zh.meetingsOnly, pressed: false })
  click(zh.mute)
  await screen.findByRole('button', { name: zh.unmute, pressed: true })
  screen.getByText(zh.mutedShort)
  click(zh.stop)
  await screen.findByText(zh.pausedListening)
  expect(call.mock.calls.filter(([, method]) => method === 'recorder/control').map(([, , req]) => req)).toEqual([
    { action: 'start' }, { action: 'set_mode', mode: 'continuous' },
    { action: 'set_mute_mic', muted: true }, { action: 'stop' },
  ])
})

it('polls live captions while visible and stops after unmount', async () => {
  vi.useFakeTimers()
  const hidden = vi.spyOn(document, 'hidden', 'get').mockReturnValue(false)
  const view = mount({ meetings: [], live: { ...overview.live, isLive: true } })
  await act(async () => { await vi.advanceTimersByTimeAsync(2000) })
  expect(view.call).toHaveBeenLastCalledWith('/earpiece', 'live', {})
  hidden.mockReturnValue(true)
  fireEvent(document, new Event('visibilitychange'))
  const count = view.call.mock.calls.length
  await act(async () => { await vi.advanceTimersByTimeAsync(60000) })
  expect(view.call).toHaveBeenCalledTimes(count)
  hidden.mockReturnValue(false)
  await act(async () => { fireEvent(document, new Event('visibilitychange')) })
  expect(view.call).toHaveBeenCalledTimes(count + 1)
  view.unmount()
  await vi.advanceTimersByTimeAsync(60000)
  expect(view.call).toHaveBeenCalledTimes(count + 1)
})

it('posts a correlated same-origin request when connection is unavailable', async () => {
  const fetch = vi.fn(async (url: string, init: RequestInit) => {
    expect(url).toBe('/earpiece/live')
    expect(init.mode).toBe('same-origin')
    expect(init.method).toBe('POST')
    const body = JSON.parse(String(init.body))
    expect(body).toEqual({ type: 'client-request', rpcId: expect.any(String), method: 'live', payload: { minutes: 3 } })
    return { ok: true, json: () => ({ type: 'server-response', rpcId: body.rpcId, result: { ok: true, value: overview.live } }) }
  })
  vi.stubGlobal('fetch', fetch)
  expect(await createEarpieceClient()('live', { minutes: 3 })).toEqual({ ok: true, data: overview.live })
  expect(fetch).toHaveBeenCalledOnce()
})

it('seeks after metadata loads, scrubs, cycles speeds and closes the custom player', () => {
  const play = vi.spyOn(HTMLMediaElement.prototype, 'play').mockResolvedValue(undefined)
  const pause = vi.spyOn(HTMLMediaElement.prototype, 'pause').mockImplementation(() => {})
  const onClose = vi.fn()
  const { container, rerender } = render(<PlaybackCapsule t={t} request={null} onClose={onClose} />)
  const audio = container.querySelector('audio')!
  expect(audio.controls).toBe(false)
  expect(audio.preload).toBe('none')
  expect(audio.classList.contains(css.hiddenAudio!)).toBe(true)
  expect(screen.queryByRole('slider')).toBeNull()
  rerender(<PlaybackCapsule t={t} request={{ segment: segments[1]!, seq: 1 }} onClose={onClose} />)
  expect(audio.getAttribute('src')).toBe('/earpiece/audio/43')
  expect(audio.currentTime).toBe(2.25)
  expect(play).toHaveBeenCalledOnce()
  Object.defineProperty(audio, 'duration', { value: 300 })
  audio.currentTime = 0
  fireEvent.loadedMetadata(audio)
  expect(audio.currentTime).toBe(2.25)
  fireEvent.change(screen.getByRole('slider'), { target: { value: '98' } })
  expect(audio.currentTime).toBe(98)
  fireEvent.loadedMetadata(audio)
  expect(audio.currentTime).toBe(98)
  screen.getByText('1:38 / 5:00')
  const speed = screen.getByRole('button', { name: zh.speed })
  expect(speed.textContent).toBe('1x')
  for (const rate of [1.25, 1.5, 1]) {
    fireEvent.click(speed)
    expect(audio.playbackRate).toBe(rate)
    expect(speed.textContent).toBe(rate + 'x')
  }
  fireEvent.play(audio)
  fireEvent.click(screen.getByRole('button', { name: zh.pause }))
  expect(pause).toHaveBeenCalledOnce()
  fireEvent.pause(audio)
  fireEvent.click(screen.getByRole('button', { name: zh.resume }))
  expect(play).toHaveBeenCalledTimes(2)
  fireEvent.click(screen.getByRole('button', { name: zh.closePlayer }))
  expect(onClose).toHaveBeenCalledOnce()
  rerender(<PlaybackCapsule t={t} request={null} onClose={onClose} />)
  expect(screen.queryByRole('slider')).toBeNull()
  expect(audio.hasAttribute('src')).toBe(false)
})

it('opens a completed todo from search even when the pending filter was selected', async () => {
  mount()
  await openTodos()
  expect(screen.queryByText(completed.task)).toBeNull()
  fireEvent.keyDown(document, { key: 'k', metaKey: true })
  const dialog = within(await screen.findByRole('dialog'))
  fireEvent.change(dialog.getByRole('searchbox'), { target: { value: '通知' } })
  fireEvent.click(await dialog.findByText(completed.task))
  expect(screen.queryByRole('dialog')).toBeNull()
  screen.getByRole('checkbox', { name: completed.task, checked: true })
})

it('keeps all todo changes disabled in read-only mode', async () => {
  const { call } = mount({ allowTodoWrites: false })
  await openTodos()
  expect((screen.getByRole('checkbox', { name: todo.task }) as HTMLInputElement).disabled).toBe(true)
  expect((screen.getByRole('button', { name: zh.deleteTodo }) as HTMLButtonElement).disabled).toBe(true)
  screen.getByText(zh.readonly)
  expect(screen.queryByPlaceholderText(zh.addTodoPlaceholder)).toBeNull()
  expect(call.mock.calls.some(([, method]) => method.startsWith('todos/'))).toBe(false)
})

it('continues from the next chunk offset and stops at the end of the transcript', async () => {
  const play = vi.spyOn(HTMLMediaElement.prototype, 'play').mockResolvedValue(undefined)
  vi.spyOn(HTMLMediaElement.prototype, 'pause').mockImplementation(() => {})
  const { container } = mount()
  fireEvent.click(await screen.findByText('无关原话'))
  const audio = container.querySelector('audio')!
  expect(audio.getAttribute('src')).toBe('/earpiece/audio/43')
  expect(audio.currentTime).toBe(2.25)
  fireEvent.ended(audio)
  expect(audio.getAttribute('src')).toBe('/earpiece/audio/44')
  expect(audio.currentTime).toBe(3.25)
  fireEvent.ended(audio)
  expect(play).toHaveBeenCalledTimes(2)
})

it('lets the user review the linked meeting draft before starting a fallback session', async () => {
  const { startSession } = mount()
  await screen.findByText('定在下周')
  fireEvent.click(within(screen.getByRole('navigation')).getByRole('button', { name: zh.navChat }))
  fireEvent.change(screen.getByRole('combobox', { name: zh.linkMeeting }), {
    target: { value: String(previous.conversationStartMs) },
  })
  const draft = screen.getByRole('textbox', { name: zh.askAi }) as HTMLTextAreaElement
  expect(draft.value).toContain(previous.title)
  expect(draft.value).toContain(String(previous.conversationStartMs))
  expect(startSession).not.toHaveBeenCalled()
  const prompt = draft.value + '\n只整理决定'
  fireEvent.change(draft, { target: { value: prompt } })
  click(zh.send)
  expect(startSession).toHaveBeenCalledOnce()
  expect(startSession).toHaveBeenCalledWith(undefined, { prompt, whenDraftExists: 'append' })
  expect(draft.value).toBe('')
})

it('shows installation errors inline and refreshes the empty workspace after retry', async () => {
  const { call } = mount({ installed: false, meetings: [], todos: [], recorder: noEngine })
  await screen.findByText(zh.standaloneGuide)
  call.mockResolvedValueOnce({ ok: false, error: 'Download failed' })
  click(zh.installEngine)
  expect(screen.getByRole('button', { name: zh.installingEngine }).hasAttribute('disabled')).toBe(true)
  expect((await screen.findByRole('alert')).textContent).toBe('Download failed')
  click(zh.installEngine)
  await screen.findByText(zh.standbyListening)
  expect(call).toHaveBeenCalledWith('/earpiece', 'recorder/control', { action: 'install_daemon' })
  expect(call.mock.calls.filter(([, method]) => method === 'overview')).toHaveLength(2)
  expect(screen.queryByRole('alert')).toBeNull()
})

it('opens records directly when the daemon is listening before the first recording', async () => {
  mount({ installed: false, meetings: [], todos: [], recorder: { ...overview.recorder, running: true } })
  await screen.findByText(zh.standbyListening)
  screen.getByText(zh.emptyMeetings)
  expect(screen.queryByText(zh.installEngine)).toBeNull()
})

it('keeps existing records accessible without a controllable engine', async () => {
  mount({ recorder: noEngine })
  await screen.findByText('定在下周')
  expect(screen.queryByText(zh.installEngine)).toBeNull()
})

it.each([
  ['undetermined', zh.needMicPermission, zh.grantPermission, { includeSystemAudio: true }],
  ['denied', zh.micDenied, zh.openSettings, { openSettings: true }],
] as const)('handles %s microphone access', async (micPermission, message, button, options) => {
  const { call } = mount({ meetings: [], recorder: { ...overview.recorder, micPermission } })
  await screen.findByText(message)
  click(button)
  await waitFor(() => expect(screen.queryByText(message)).toBeNull())
  expect(call).toHaveBeenCalledWith('/earpiece', 'recorder/control', { action: 'authorize', ...options })
})

it.each(['missing', 'error'] as const)('starts a background model download when the state is %s', async modelStatus => {
  const { call } = mount({ meetings: [], recorder: { ...overview.recorder, modelStatus } })
  await screen.findByText(zh.needModel)
  click(zh.downloadModel)
  await screen.findByRole('progressbar', { name: zh.downloadingModel })
  screen.getByText('0%')
  expect(call).toHaveBeenCalledWith('/earpiece', 'recorder/control', { action: 'install_model' })
})

it('refreshes download progress every 1.5 seconds only while visible and downloading', async () => {
  vi.useFakeTimers()
  const hidden = vi.spyOn(document, 'hidden', 'get').mockReturnValue(false)
  const { call, data } = mount({ meetings: [], recorder: {
    ...overview.recorder, running: true, modelStatus: 'downloading', modelProgress: null,
  } })
  const advance = (ms: number) => act(async () => { await vi.advanceTimersByTimeAsync(ms) })
  await advance(0)
  expect(screen.getByRole('progressbar').hasAttribute('value')).toBe(false)
  data.recorder = { ...data.recorder, modelProgress: 0.42 }
  await advance(1499)
  expect(call).toHaveBeenCalledOnce()
  await advance(1)
  screen.getByText('42%')
  expect(screen.getByRole('progressbar').getAttribute('value')).toBe('0.42')
  hidden.mockReturnValue(true)
  fireEvent(document, new Event('visibilitychange'))
  await advance(6000)
  expect(call).toHaveBeenCalledTimes(2)
  hidden.mockReturnValue(false)
  await act(async () => { fireEvent(document, new Event('visibilitychange')) })
  data.recorder = { ...data.recorder, modelStatus: 'ready' }
  await advance(1500)
  expect(screen.queryByRole('progressbar')).toBeNull()
  await advance(1500)
  expect(call).toHaveBeenCalledTimes(4)
})

it('shows the desktop app with a standby dot and suppresses setup and duplicate recording', async () => {
  const { container } = mount({ recorder: {
    ...overview.recorder, externalAppRunning: true, micPermission: 'denied', modelStatus: 'missing',
  } })
  await screen.findByText(zh.appListening)
  expect(container.querySelector('[data-state="standbyListening"]')).toBeTruthy()
  expect(screen.queryByText(zh.micDenied)).toBeNull()
  expect(screen.queryByText(zh.downloadModel)).toBeNull()
  expect(screen.getByRole('button', { name: zh.start }).hasAttribute('disabled')).toBe(true)
})

it('submits a summary request once and reloads saved minutes and todos on return from chat', async () => {
  const { props, sessions, inputActions } = chatRuntime()
  const empty = { ...meeting, summary: '', totalTodoCount: 0, pendingTodoCount: 0 }
  const { call, data } = mount({ meetings: [empty], todos: [] }, sessions, props)
  await screen.findByText(zh.noMinutesYet)
  click(zh.generateMinutes)
  await waitFor(() => expect(inputActions.submit).toHaveBeenCalledOnce())
  const prompt = inputActions.setDraft.mock.calls[0]![0]
  for (const part of ['earpiece_read_meeting', 'earpiece_save_summary', meeting.day, String(start)]) {
    expect(prompt).toContain(part)
  }
  const saved = { ...empty, summary: '新的会议结论' }
  data.meetings = [saved]
  call.mockClear()
  click(zh.navRecords)
  await screen.findByText(saved.summary, { selector: 'p' })
  expect(screen.queryByText(zh.generateMinutes)).toBeNull()
  expect(call).toHaveBeenCalledWith('/earpiece', 'overview', expect.anything())
  fireEvent.click(within(screen.getByRole('navigation')).getByRole('button', { name: zh.navChat }))
  call.mockClear()
  await openTodos()
  expect(call).toHaveBeenCalledWith('/earpiece', 'overview', expect.anything())
  expect(inputActions.submit).toHaveBeenCalledOnce()
})

it('renders structured five-section Markdown minutes cleanly and strips Markdown in sidebar preview', async () => {
  const structured = [
    '### 核心结论',
    '- 产研侧优先完成 H5 网站样式并先行上线，**不等待文案全部定稿**。',
    '',
    '### 解决方案与推进共识',
    '- **页面结构排布共识**',
    '  - 单页纵向排布：按对外文档第一章各小节与结语从上至下同页呈现。',
  ].join('\n')
  mount({ meetings: [{ ...meeting, summary: structured, keyPoints: [] }], todos: [] })
  await screen.findByText('解决方案与推进共识', { selector: 'h4' })
  expect(screen.getByText('页面结构排布共识', { selector: 'strong' })).toBeTruthy()
  expect(screen.getByText('不等待文案全部定稿', { selector: 'strong' })).toBeTruthy()
  expect(screen.getByText('单页纵向排布：按对外文档第一章各小节与结语从上至下同页呈现。')).toBeTruthy()
  const preview = document.querySelector('button[aria-current="true"] span')?.textContent ?? ''
  expect(preview).toContain('产研侧优先完成 H5 网站样式并先行上线，不等待文案全部定稿。')
  expect(preview).not.toContain('###')
  expect(preview).not.toContain('**')
})

it('folds noise snippets, allows deleting minutes and adding/deleting quick notes, and auto-summarizes after call ends', async () => {
  const { props, sessions, inputActions } = chatRuntime()
  const now = Date.now()
  const today = new Intl.DateTimeFormat('sv-SE').format(new Date(now))
  const callMeeting = {
    ...meeting, day: today, conversationStartMs: now - 60_000, conversationEndMs: now - 5_000,
    title: '产品评审', summary: '', keyPoints: [], segmentCount: 4, isNoiseSnippet: false,
  }
  const noiseMeeting = {
    ...meeting, day: today, conversationStartMs: now - 300_000, conversationEndMs: now - 295_000,
    title: '零碎杂音', summary: '', keyPoints: [], segmentCount: 1, isDualTrack: false, isNoiseSnippet: true,
  }
  const { call, data } = mount({
    meetings: [callMeeting, noiseMeeting],
    todos: [],
    recorder: {
      controllable: true, running: true, mode: 'meetingsOnly', mutedMic: false,
      micLevel: 0.2, systemLevel: 0.3, activeMeetingName: null, source: 'daemon',
      externalAppRunning: false, pendingChunks: 0, lastCallEndedAtMs: now - 2_000,
    },
  }, sessions, props)

  // Post-call auto-summary fires in background without switching away from Records.
  await waitFor(() => expect(inputActions.submit).toHaveBeenCalledOnce())
  expect(screen.getByText(zh.autoSummarizing)).toBeTruthy()
  expect(screen.getByText(new RegExp(zh.noiseSnippets))).toBeTruthy()

  // Quick note add & delete on meeting detail.
  const noteInput = await screen.findByPlaceholderText(zh.addNotePlaceholder)
  fireEvent.change(noteInput, { target: { value: '千问 Qwen3 专有名词' } })
  fireEvent.keyDown(noteInput, { key: 'Enter' })
  await waitFor(() => expect(call).toHaveBeenCalledWith('/earpiece', 'notes/add', {
    text: '千问 Qwen3 专有名词', day: today, conversationStartMs: callMeeting.conversationStartMs,
  }))

  // Remove minutes button calls summaries/delete.
  data.meetings = [{ ...callMeeting, summary: '### 核心结论\n- 已确认方案' }, noiseMeeting]
  click(zh.navTodos)
  click(zh.navRecords)
  const removeBtn = await screen.findByRole('button', { name: zh.deleteMinutes })
  fireEvent.click(removeBtn)
  await waitFor(() => expect(call).toHaveBeenCalledWith('/earpiece', 'summaries/delete', {
    day: today, conversationStartMs: callMeeting.conversationStartMs,
  }))
})
