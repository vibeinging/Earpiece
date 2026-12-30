import { execFileSync } from 'node:child_process'
import { mkdtempSync, mkdirSync, readFileSync, symlinkSync, rmSync, writeFileSync } from 'node:fs'
import { createServer } from 'node:http'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { Context } from '@deepseek-ai/cordis'
import type { ConnectionRpcHandler } from '@deepseek-ai/dsh-client-connection'
import type { ToolDefinition, ToolRunContext } from '@deepseek-ai/dsh-tools'
import { afterEach, beforeEach, expect, it, vi } from 'vitest'
import { DaemonBridge } from '../src/daemon-bridge.ts'
import * as plugin from '../src/index.ts'
import { EarpieceRepository, resolveEarpiecePaths } from '../src/index.ts'
import { dispatchEarpiece, earpieceRoute } from '../src/rpc-host.ts'
import { createEarpieceTools, safety } from '../src/tools.ts'

let dataDir: string
let repo: EarpieceRepository
const day = new Date().toLocaleDateString('sv-SE')
const start = Date.now() - 600_000
const signal = new AbortController().signal

beforeEach(() => {
  dataDir = mkdtempSync(join(tmpdir(), 'dsh-earpiece-'))
  repo = new EarpieceRepository({ dataDir })
})
afterEach(() => {
  vi.unstubAllEnvs()
  rmSync(dataDir, { recursive: true, force: true })
})

function fixture(old = false, key = 'manual_todos_v1') {
  const db = new DatabaseSync(repo.paths.dbPath)
  try {
    db.exec(`
      CREATE TABLE segments(id INTEGER PRIMARY KEY, day TEXT, startMS INTEGER, endMS INTEGER, text TEXT, speakerID TEXT
        ${old ? '' : ', speakerLabel TEXT, mergedIntoID INTEGER, refinedText TEXT, translatedText TEXT, speakerSource TEXT, speakerScore REAL'});
      CREATE TABLE speakers(id TEXT PRIMARY KEY,name TEXT,isSelf INTEGER,source TEXT,updatedMS INTEGER);
      CREATE TABLE notes(id INTEGER PRIMARY KEY, createdMS INTEGER, day TEXT, text TEXT, conversationStartMS INTEGER);
      CREATE TABLE meta(key TEXT PRIMARY KEY,value TEXT);
      CREATE TABLE conversation_summaries(day TEXT, conversationStartMS INTEGER, conversationEndMS INTEGER, title TEXT,
        summary TEXT, keyPointsJSON TEXT, actionItemsJSON TEXT, dismissedTasksJSON TEXT, model TEXT, updatedMS INTEGER,
        PRIMARY KEY(day,conversationStartMS));
      INSERT INTO speakers VALUES('abc','小王',0,'manual',1);
      INSERT INTO segments(id,day,startMS,endMS,text,speakerID) VALUES
        (1,'${day}',${start},${start+1000},'重试六秒','abc'),
        (2,'${day}',${start+2000},${start+3000},'收到',NULL),
        (3,'${day}',${start+500000},${start+501000},'另一个会议',NULL);
      INSERT INTO notes VALUES(1,${start+1000},'${day}','重试窗口',${start});
      INSERT INTO conversation_summaries VALUES('${day}',${start},${start+3000},'评审','重试方案',
        '["限制次数"]','[{"id":"a","task":"重试测试","owner":"我","segmentID":1,"timeMS":${start},"extra":42}]','["旧任务"]','m',0);
    `)
    if (!old) db.exec(`
      CREATE TABLE chunks(id INTEGER PRIMARY KEY, startMS INTEGER, filePath TEXT);
      INSERT INTO chunks VALUES(11,${start-250},'recordings/test.wav'),(12,${start+2010},'test.m4a');
      ALTER TABLE segments ADD COLUMN chunkID INTEGER;
      UPDATE segments SET chunkID=10+id;
      UPDATE segments SET refinedText='重试 6 秒', translatedText='retry',speakerLabel='对方' WHERE id=1;
      INSERT INTO segments(id,day,startMS,endMS,text,mergedIntoID) VALUES(4,'${day}',${start},${start+1},'已合并',1);
    `)
    db.prepare('INSERT INTO meta VALUES(?,?)').run(key, JSON.stringify([
      { id: 'b', day, task: '复查', createdMs: start, conversationStartMs: start, isDone: false, extra: 'keep' },
    ]))
  } finally { db.close() }
  writeLive(Date.now())
}

function writeLive(updatedAtMS: number) {
  writeFileSync(repo.paths.liveJsonPath, JSON.stringify({
    updatedAtMS, utterances: [{ startMS: Date.now() - 500, text: '现在开会', track: 'peer', translatedText: 'meeting', isFinal: false }],
  }))
}

it('resolves overrides, Apple legacy fallback, Windows and Linux without creating a database', () => {
  expect(repo.getOverview()).toMatchObject({ installed: false, recorder: { source: 'none', controllable: false }, meetings: [], todos: [] })
  expect(() => repo.addManualTodo('新任务')).toThrow('未找到')
  expect(repo.paths.exists).toBe(false)
  const env = { EARPIECE_DATA_DIR: '/env' }
  expect(resolveEarpiecePaths(dataDir, env).dataDir).toBe(dataDir)
  expect(resolveEarpiecePaths(undefined, env, 'linux').dataDir).toBe('/env')
  expect(resolveEarpiecePaths('', {}, 'linux', '/home/me').dataDir).toBe('/home/me/.local/share/Earpiece')
  expect(resolveEarpiecePaths('', {}, 'win32', 'C:\\me').dbPath).toBe('C:\\me\\AppData\\Roaming\\Earpiece\\earpiece.sqlite3')
  expect(resolveEarpiecePaths('', { APPDATA: 'D:\\data' }, 'win32').dataDir).toBe('D:\\data\\Earpiece')
  const mac = () => resolveEarpiecePaths('', {}, 'darwin', dataDir)
  expect(mac().dataDir).toMatch(/Earpiece$/)
  const legacy = join(dataDir, 'Library/Application Support/A-ear')
  mkdirSync(legacy, { recursive: true })
  writeFileSync(join(legacy, 'earpiece.sqlite3'), '')
  expect(mac().dataDir).toBe(legacy)
})

it.each([false, true])('groups meetings and reads notes, speakers and transcript (legacy=%s)', old => {
  fixture(old)
  expect(repo.listMeetings({ day })).toHaveLength(2)
  const detail = repo.readMeeting(day, start)
  expect(detail.meeting).toMatchObject({ title: '评审', segmentCount: 2, keyPoints: ['限制次数'],
    isDualTrack: !old, speakers: ['小王'], pendingTodoCount: 2 })
  expect(detail.segments).toMatchObject([
    { chunkId: old ? 0 : 11, offsetMs: old ? 0 : 250 }, { chunkId: old ? 0 : 12, offsetMs: 0 },
  ])
  expect(detail.notes[0]?.text).toBe('重试窗口')
  expect(detail.segments[0]).toMatchObject({ text: old ? '重试六秒' : '重试 6 秒', translatedText: old ? null : 'retry' })
  expect(repo.readMeeting(day, start, 2)).toMatchObject({ truncated: true, segments: [{ text: '重试' }] })
  expect(repo.search('重试').map(hit => typeof hit === 'string' ? hit : hit.kind).sort()).toEqual(['note','segment','summary','todo'])
  expect(repo.search('')).toContain('小王')
  expect(repo.search('', { speaker: '小王' })).toHaveLength(1)
  expect(repo.search('%')).toEqual([])
})

it('keeps recent committed speech when live data expires or is incomplete', () => {
  fixture()
  expect(repo.readLiveTranscript(1)).toMatchObject({ isLive: true, recentCommittedCount: 0,
    utterances: [{ speakerLabel: '对方', track: 'peer', isFinal: false, translatedText: 'meeting' }] })
  writeLive(Date.now() - 16 * 60000)
  expect(repo.readLiveTranscript()).toMatchObject({ isLive: false, recentCommittedCount: 3 })
  expect(new EarpieceRepository({ dataDir, liveFreshMinutes: 20 }).status().isLive).toBe(true)
  writeFileSync(repo.paths.liveJsonPath, '{')
  expect(repo.readLiveTranscript(15, 1).recentCommittedCount).toBe(3)
  expect(repo.readLiveTranscript(15, 1).utterances[0]?.text).toBe('另一个会议')
})

it.each(['manual_todos', 'manual_todos_v1'])('persists edits under %s without losing unknown fields', key => {
  fixture(false, key)
  const added = repo.addManualTodo('新增', '小王', day, start, '评审')
  expect(repo.toggleTodo(added.id, 'manual', true).updated).toBe(true)
  expect(repo.toggleTodo('a', 'ai', true).updated).toBe(true)
  expect(repo.toggleTodo('a', 'manual', true).updated).toBe(false)
  expect(new EarpieceRepository({ dataDir }).listTodos()).toMatchObject([{ id: 'b' }])
  const db = new DatabaseSync(repo.paths.dbPath, { readOnly: true })
  try {
    expect(db.prepare('SELECT value FROM meta WHERE key=?').get(key)?.value).toContain('keep')
    expect(db.prepare('SELECT actionItemsJSON FROM conversation_summaries').get()?.actionItemsJSON).toContain('"extra":42')
    expect(repo.deleteTodo('a', 'ai')).toBe(true)
    expect(repo.deleteTodo(added.id, 'manual')).toBe(true)
    expect(db.prepare('SELECT dismissedTasksJSON FROM conversation_summaries').get()?.dismissedTasksJSON).toBe('["旧任务","重试测试"]')
    expect(repo.listTodos(true)).toHaveLength(1)
  } finally { db.close() }
})

it('rolls back malformed todo data and releases the writer', () => {
  fixture()
  const db = new DatabaseSync(repo.paths.dbPath)
  try {
    db.exec("UPDATE meta SET value='broken'")
    expect(repo.getOverview().meetings).toHaveLength(2)
    expect(() => repo.addManualTodo('new')).toThrow('JSON')
    expect(db.prepare('SELECT value FROM meta').get()?.value).toBe('broken')
    db.exec("UPDATE meta SET value='[]'")
    expect(repo.addManualTodo('new').task).toBe('new')
  } finally { db.close() }
})

it('defaults overview to 60 meetings and pending todos while honoring overrides', () => {
  fixture()
  const overview = vi.spyOn(repo, 'getOverview')
  expect(dispatchEarpiece(repo, 'overview', {}).ok).toBe(true)
  expect(overview).toHaveBeenCalledWith({ limitMeetings: 60, includeDoneTodos: false })
  const options = { limitMeetings: 1, includeDoneTodos: true }
  expect(dispatchEarpiece(repo, 'overview', options).ok).toBe(true)
  expect(overview).toHaveBeenLastCalledWith(options)
})

it('returns speaker names and filtered search hits over RPC', () => {
  fixture()
  expect(dispatchEarpiece(repo, 'search', {})).toMatchObject({ ok: true, data: expect.arrayContaining(['小王']) })
  const query = { query: '重试', speaker: '小王', days: 2, limit: 1 }
  expect(dispatchEarpiece(repo, 'search', query)).toMatchObject({
    ok: true, data: [{ kind: 'segment', speakerLabel: '小王' }],
  })
})

it.each([
  ['search', { days: 0 }], ['search', { limit: 1.5 }], ['search', { extra: true }],
  ['todos/add', { task: '' }], ['todos/add', { task: 'x', day: '2026-02-30' }],
  ['todos/add', { task: 'x', conversationStartMs: -1 }], ['todos/add', { task: 'x', id: 'b' }],
  ['todos/delete', { id: '', source: 'ai' }], ['todos/delete', { id: 'b', source: 'other' }],
  ['todos/delete', { id: 'b', source: 'manual', isDone: false }],
] as const)('rejects invalid %s payload %j', (method, payload) => {
  expect(dispatchEarpiece(repo, method, payload)).toEqual({ ok: false, error: '耳返请求参数无效' })
})

it('rejects writes from the repository, tools and RPC when disabled', async () => {
  fixture()
  const locked = new EarpieceRepository({ dataDir, allowTodoWrites: false })
  expect(() => locked.deleteTodo('b', 'manual')).toThrow('禁用')
  const tool = createEarpieceTools(locked).find(t => t.name === 'earpiece_todos')!
  expect(await tool.execute({ action: 'add', task: 'no' }, { signal } as ToolRunContext)).toMatchObject({ ok: false, error: expect.stringContaining('禁用') })
  expect(dispatchEarpiece(locked, 'todos/toggle', { id: 'a', source: 'ai', isDone: true }).ok).toBe(false)
  expect(dispatchEarpiece(locked, 'todos/add', { task: 'no' }).ok).toBe(false)
  expect(dispatchEarpiece(locked, 'todos/delete', { id: 'b', source: 'manual' }).ok).toBe(false)
  expect(repo.listTodos()).toHaveLength(2)
})

it('checks write permission before probing and falls back only before sending a command', async () => {
  fixture()
  const bridge = new DaemonBridge(dataDir, join(dataDir, 'missing'))
  const probe = vi.spyOn(bridge, 'getStatus')
  const send = vi.spyOn(bridge, 'todoToggle')
  const run = (db: EarpieceRepository) => createEarpieceTools(db, bridge).find(t => t.name === 'earpiece_todos')!
    .execute({ action: 'toggle', id: 'a', source: 'ai', isDone: true }, { signal } as ToolRunContext)
  try {
    expect(await run(new EarpieceRepository({ dataDir, allowTodoWrites: false }))).toMatchObject({ ok: false })
    expect(probe).not.toHaveBeenCalled()
    expect(await run(repo)).toMatchObject({ ok: true, data: { updated: true } })
    expect(repo.listTodos(true).find(t => t.id === 'a')?.isDone).toBe(true)
    expect(send).not.toHaveBeenCalled()
  } finally { await bridge.dispose() }
})

it('loads all tools and RPCs through Cordis and disposes them with the plugin', async () => {
  fixture()
  const ctx = new Context()
  const tools = new Map<string, ToolDefinition>()
  let handler: ConnectionRpcHandler | undefined
  let prompt: (() => string) | undefined
  ctx.provide('tools', { register(tool: ToolDefinition) {
    tools.set(tool.name, tool)
    return () => { tools.delete(tool.name) }
  } })
  ctx.provide('connection', { rpc: { handle(channel: string, fn: ConnectionRpcHandler) {
    expect(channel).toBe('/earpiece')
    handler = fn
    return async () => { handler = undefined }
  } } })
  ctx.provide('systemPrompt', { context(p: { text: () => string }) {
    prompt = p.text
    return () => { prompt = undefined }
  } })
  vi.stubEnv('PATH', '')
  const fiber = await ctx.plugin(plugin, { dataDir })
  try {
    await vi.waitFor(() => expect(prompt?.()).toContain(safety))
    expect(prompt?.()).toContain('正在开会')
    expect(tools.size).toBe(6)
    const cases = [
      ['live_transcript', {}, { isLive: true }], ['list_meetings', { day }, expect.any(Array)],
      ['read_meeting', { day, conversationStartMs: start }, { meeting: { title: '评审' } }],
      ['search', { query: '重试' }, expect.any(Array)], ['todos', { action: 'add', task: '工具新增' }, { task: '工具新增' }],
    ] as const
    for (const [name, args, data] of cases) {
      const value = await tools.get('earpiece_' + name)!.execute(args, { signal } as ToolRunContext)
      expect(value).toMatchObject({ warning: safety, ok: true, data })
    }
    for (const [method, payload] of [
      ['overview', {}], ['meeting', { day, conversationStartMs: start }], ['live', {}],
      ['todos/toggle', { id: 'a', source: 'ai', isDone: true }],
    ] as const) {
      expect(await handler!(method, payload, signal)).toMatchObject({ ok: true, value: { ok: true } })
    }
    expect(repo.listTodos().some(t => t.id === 'a')).toBe(false)
    expect(dispatchEarpiece(repo, 'todos/toggle', { id: 'a', source: 'ai', isDone: 'false' }).ok).toBe(false)
  } finally { await fiber.dispose() }
  expect(handler).toBeUndefined()
  expect(prompt).toBeUndefined()
  expect(tools.size).toBe(0)
})

it('serves only loopback JSON envelopes with matching origin and method', async () => {
  fixture()
  const route = earpieceRoute(repo)
  const server = createServer(route.handler)
  await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve))
  try {
    const address = server.address()
    if (!address || typeof address === 'string') throw new Error('missing port')
    const origin = 'http://127.0.0.1:' + address.port
    const post = (site: string, method = 'overview', payload = {}, path = method) => fetch(origin + '/earpiece/' + path, {
      method: 'POST', headers: { origin: site, 'content-type': 'application/json' },
      body: JSON.stringify({ type: 'client-request', rpcId: '1', method, payload }),
    })
    expect((await post('https://example.org')).status).toBe(403)
    expect((await post(origin, 'todos/toggle', {}, 'overview')).status).toBe(400)
    expect(await (await post(origin)).json()).toMatchObject({ type: 'server-response', rpcId: '1', result: { ok: true, value: { ok: true, data: { installed: true } } } })
    const rpc = async (method: string, payload: object) => (await (await post(origin, method, payload)).json()).result.value
    const input = { task: '核对版本', owner: '小王', day, conversationStartMs: start, sourceTitle: '评审' }
    const added = await rpc('todos/add', input)
    expect(added).toMatchObject({ ok: true, data: { ...input, source: 'manual', id: expect.any(String) } })
    const target = { id: added.data.id, source: 'manual' }
    expect(await rpc('search', { query: input.task })).toMatchObject({ ok: true, data: [{ kind: 'todo' }] })
    expect(await rpc('todos/delete', target)).toEqual({ ok: true, data: { id: target.id, deleted: true } })
    expect(await rpc('todos/delete', target)).toEqual({ ok: true, data: { id: target.id, deleted: false } })
    expect(repo.listTodos(true)).toHaveLength(2)
  } finally { await new Promise<void>(resolve => server.close(() => resolve())) }
})

it('uses the native app key for the first manual todo and encodes both time spellings', () => {
  fixture()
  const db = new DatabaseSync(repo.paths.dbPath)
  try {
    db.exec('DELETE FROM meta')
    const added = repo.addManualTodo('首次创建', '我', day, start)
    const row = db.prepare("SELECT value FROM meta WHERE key='manual_todos'").get()
    expect(JSON.parse(String(row?.value))).toMatchObject([{
      id: added.id, conversationStartMS: start, conversationStartMs: start,
      createdMS: added.timeMs, createdMs: added.timeMs, isDone: false,
    }])
  } finally { db.close() }
})

it('switches from late Web fallback to native RPC without duplicate routes and releases both', async () => {
  const ctx = new Context()
  ctx.provide('tools', { register: () => () => {} })
  const prompt = vi.fn()
  ctx.provide('systemPrompt', { context: prompt })
  const fiber = await ctx.plugin(plugin, { dataDir, injectSystemPromptContext: false, autoStartDaemon: false })
  const unregister = vi.fn()
  const register = vi.fn(() => unregister)
  const dispose = vi.fn(async () => {})
  const handle = vi.fn(() => dispose)
  try {
    ctx.provide('webServer', { register })
    await vi.waitFor(() => expect(register).toHaveBeenCalledTimes(1))
    expect(register).toHaveBeenCalledWith(expect.objectContaining({ path: '/earpiece', kind: 'prefix' }))
    ctx.provide('connection', { rpc: { handle } })
    await vi.waitFor(() => expect(handle).toHaveBeenCalledTimes(1))
    expect(register).toHaveBeenLastCalledWith(expect.objectContaining({ path: '/earpiece/audio', kind: 'prefix' }))
    expect(unregister).toHaveBeenCalledTimes(1)
    expect(prompt).not.toHaveBeenCalled()
  } finally { await fiber.dispose() }
  expect(dispose).toHaveBeenCalledTimes(1)
  expect(unregister.mock.calls.length).toBe(register.mock.calls.length)
})

it('does not overwrite a second task with the same ID or accept impossible dates', () => {
  fixture()
  const db = new DatabaseSync(repo.paths.dbPath)
  try {
    const raw = JSON.stringify([{ id: 'b', task: 'one' }, { id: 'b', task: 'two' }])
    db.prepare('UPDATE meta SET value=?').run(raw)
    expect(() => repo.toggleTodo('b', 'manual', true)).toThrow('重复')
    expect(() => repo.addManualTodo('bad', '我', '2026-02-30')).toThrow('日期')
    expect(db.prepare('SELECT value FROM meta').get()?.value).toBe(raw)
  } finally { db.close() }
})

it('reads Windows action timestamps, limits translated content and keeps done todos on request', () => {
  fixture()
  const db = new DatabaseSync(repo.paths.dbPath)
  try {
    db.prepare('UPDATE conversation_summaries SET actionItemsJSON=?').run(JSON.stringify([
      { id: 'win', task: '核对', timeMs: start, segmentId: 1, isDone: true },
    ]))
  } finally { db.close() }
  const limited = new EarpieceRepository({ dataDir, maxTranscriptChars: 8 })
  expect(limited.readMeeting(day, start, 100)).toMatchObject({
    truncated: true, segments: [{ text: '重试 6 秒', translatedText: 're' }],
  })
  const overview = limited.getOverview({ limitMeetings: 1, includeDoneTodos: true })
  expect(overview.meetings).toHaveLength(1)
  expect(overview.pendingTodoCount).toBe(1)
  expect(overview.todos).toContainEqual(expect.objectContaining({ id: 'win', timeMs: start, segmentId: 1, isDone: true }))
})

it('streams registered recordings with bounded, open and suffix ranges', async () => {
  fixture()
  mkdirSync(join(dataDir, 'recordings'))
  writeFileSync(join(dataDir, 'recordings/test.wav'), '0123456789')
  writeFileSync(join(dataDir, 'test.m4a'), 'sample')
  const server = createServer(earpieceRoute(repo).handler)
  await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve))
  try {
    const address = server.address()
    if (!address || typeof address === 'string') throw new Error('missing port')
    const audio = (id: number, headers = {}) => fetch(`http://127.0.0.1:${address.port}/earpiece/audio/${id}`, { headers })
    const full = await audio(12)
    expect(full.status).toBe(200)
    expect(full.headers.get('content-type')).toBe('audio/mp4')
    expect(await full.text()).toBe('sample')
    for (const [range, bounds, body] of [
      ['bytes=2-4', '2-4', '234'], ['bytes=8-', '8-9', '89'], ['bytes=-3', '7-9', '789'], ['bytes=9-20', '9-9', '9'],
    ]) {
      const result = await audio(11, { range })
      expect(result.status).toBe(206)
      expect(result.headers.get('content-type')).toBe('audio/wav')
      expect(result.headers.get('accept-ranges')).toBe('bytes')
      expect(result.headers.get('content-range')).toBe('bytes ' + bounds + '/10')
      expect(await result.text()).toBe(body)
    }
    for (const range of ['bytes=10-', 'bytes=-0', 'bytes=5-3', 'bytes=0-1,3-5']) {
      const invalid = await audio(11, { range })
      expect(invalid.status).toBe(416)
      expect(invalid.headers.get('content-range')).toBe('bytes */10')
    }
    expect((await audio(11, { origin: 'https://example.org' })).status).toBe(403)
    expect((await audio(99)).status).toBe(404)
  } finally { await new Promise<void>(resolve => server.close(() => resolve())) }
})

it('rejects non-audio files, traversal and symlink escapes even for registered paths', () => {
  fixture()
  const outside = mkdtempSync(dataDir + '-other-')
  const db = new DatabaseSync(repo.paths.dbPath)
  try {
    writeFileSync(join(outside, 'private.wav'), 'private')
    symlinkSync(outside, join(dataDir, 'link'), 'junction')
    for (const path of ['earpiece.sqlite3', join(outside, 'private.wav'), 'link/private.wav', 'missing.wav']) {
      db.prepare('UPDATE chunks SET filePath=? WHERE id=11').run(path)
      expect(repo.getChunkAudioPath(11)).toBeNull()
    }
  } finally {
    db.close()
    rmSync(outside, { recursive: true, force: true })
  }
})

it.skipIf(process.platform === 'win32')('controls one NDJSON daemon through native RPC and shuts it down with Cordis', async () => {
  fixture()
  const daemonBin = join(dataDir, 'aearctl')
  writeFileSync(daemonBin, `#!/usr/bin/env node
const fs = require('node:fs')
const dir = process.env.EARPIECE_DATA_DIR
fs.writeFileSync(dir + '/args', JSON.stringify(process.argv.slice(2)))
const state = { running: false, mode: 'meetingsOnly', mutedMic: false, micLevel: 0.2, systemLevel: 0.5, activeMeetingName: null }
require('node:readline').createInterface({ input: process.stdin }).on('line', line => {
  const req = JSON.parse(line)
  const { id, cmd, muted, mode, source, isDone } = req
  if (cmd.startsWith('todo_')) {
    fs.appendFileSync(dir + '/writes', line + '\\n')
    if (req.task === '拒绝') return console.log(JSON.stringify({ id, ok: false, error: '拒绝写入' }))
    const data = cmd === 'todo_toggle' ? { updated: true, id, isDone }
      : cmd === 'todo_delete' ? { deleted: true, id }
      : { ...req, id: 'new', source: 'manual', isDone: false, timeMs: 1, segmentId: null }
    return console.log(JSON.stringify({ id, ok: true, data }))
  }
  if (cmd === 'shutdown') {
    fs.writeFileSync(process.env.EARPIECE_DATA_DIR + '/shutdown', id)
    process.exit(0)
  }
  if (cmd === 'start' || cmd === 'stop') state.running = cmd === 'start'
  if (cmd === 'set_mute_mic') state.mutedMic = muted
  if (cmd === 'set_mode') state.mode = mode
  console.log(JSON.stringify({ id, ok: true, data: state }))
})
`, { mode: 0o755 })
  const ctx = new Context()
  let handler: ConnectionRpcHandler
  let todos: ToolDefinition
  ctx.provide('tools', { register(tool: ToolDefinition) {
    if (tool.name === 'earpiece_todos') todos = tool
    return () => {}
  } })
  ctx.provide('connection', { rpc: { handle(_: string, fn: ConnectionRpcHandler) {
    handler = fn
    return async () => {}
  } } })
  const fiber = await ctx.plugin(plugin, { dataDir, daemonBin })
  try {
    await vi.waitFor(() => expect(handler).toBeDefined())
    const before = repo.listTodos(true)
    const run = (args: Record<string, unknown>) => todos.execute(args, { signal } as ToolRunContext)
    const add = { task: '确认版本', owner: '我', day, conversationStartMs: start, sourceTitle: '评审' }
    expect(await run({ action: 'add', ...add })).toMatchObject({ ok: true, data: { ...add, id: 'new' } })
    expect(JSON.parse(readFileSync(join(dataDir, 'args'), 'utf8'))).toEqual(['daemon', '--data-dir', dataDir])
    const toggle = { id: 'a', source: 'ai', isDone: true }
    expect(await run({ action: 'toggle', ...toggle })).toMatchObject({ ok: true, data: { updated: true, id: 'a' } })
    expect(await handler('todos/toggle', { ...toggle, isDone: false }, signal)).toMatchObject({
      value: { ok: true, data: { updated: true, id: 'a', isDone: false } },
    })
    expect(await run({ action: 'delete', id: 'b', source: 'manual' })).toMatchObject({ ok: true, data: { deleted: true } })
    expect(await run({ action: 'add', task: '拒绝' })).toMatchObject({ ok: false, error: '拒绝写入' })
    expect(await handler('todos/add', { task: '' }, signal)).toMatchObject({ value: { ok: false, error: '耳返请求参数无效' } })
    expect(await handler('todos/delete', { id: 'b' }, signal)).toMatchObject({ value: { ok: false, error: '耳返请求参数无效' } })
    expect(await handler('todos/add', add, signal)).toMatchObject({ value: { ok: true, data: { ...add, id: 'new' } } })
    expect(await handler('todos/delete', { id: 'a', source: 'ai' }, signal)).toMatchObject({
      value: { ok: true, data: { id: 'a', deleted: true } },
    })
    expect(await handler('todos/add', { task: '拒绝' }, signal)).toMatchObject({
      value: { ok: false, error: expect.stringContaining('拒绝写入') },
    })
    expect(repo.listTodos(true)).toEqual(before)
    expect(readFileSync(join(dataDir, 'writes'), 'utf8').trim().split('\n').map(line => JSON.parse(line))).toEqual([
      { cmd: 'todo_add', id: expect.any(String), ...add },
      { cmd: 'todo_toggle', ...toggle },
      { cmd: 'todo_toggle', ...toggle, isDone: false },
      { cmd: 'todo_delete', id: 'b', source: 'manual' },
      { cmd: 'todo_add', id: expect.any(String), task: '拒绝' },
      { cmd: 'todo_add', id: expect.any(String), ...add },
      { cmd: 'todo_delete', id: 'a', source: 'ai' },
      { cmd: 'todo_add', id: expect.any(String), task: '拒绝' },
    ])
    const control = (payload: unknown) => handler('recorder/control', payload, signal)
    expect(await control({ action: 'set_mute_mic', muted: 'false' })).toMatchObject({ value: { ok: false } })
    expect(await control({ action: 'shutdown' })).toMatchObject({ value: { ok: false } })
    expect(await control({ action: 'start' })).toMatchObject({ value: { data: { running: true } } })
    await control({ action: 'set_mode', mode: 'continuous' })
    await control({ action: 'set_mute_mic', muted: true })
    expect(await handler('overview', {}, signal)).toMatchObject({ value: { data: { recorder: {
      controllable: true, source: 'daemon', running: true, mode: 'continuous', mutedMic: true, micLevel: 0.2,
    } } } })
    expect(await Promise.all([control({ action: 'toggle' }), control({ action: 'toggle' })])).toMatchObject([
      { value: { data: { running: false } } }, { value: { data: { running: true } } },
    ])
  } finally { await fiber.dispose() }
  expect(readFileSync(join(dataDir, 'shutdown'), 'utf8')).toMatch(/^\d+$/)
})

it('keeps the app visible without an executable and rejects control through HTTP', async () => {
  fixture()
  vi.stubEnv('PATH', '')
  const bridge = new DaemonBridge(dataDir)
  try {
    expect(await bridge.getStatus(true)).toMatchObject({ source: 'app', controllable: false })
    const server = createServer(earpieceRoute(repo, bridge).handler)
    await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve))
    try {
      const address = server.address()
      if (!address || typeof address === 'string') throw new Error('missing port')
      const response = await fetch(`http://127.0.0.1:${address.port}/earpiece/recorder/control`, {
        method: 'POST', headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ type: 'client-request', rpcId: '1', method: 'recorder/control', payload: { action: 'start' } }),
      })
      expect(await response.json()).toMatchObject({ result: { ok: true, value: { ok: false, error: expect.stringContaining('未找到') } } })
    } finally { await new Promise<void>(resolve => server.close(() => resolve())) }
  } finally { vi.unstubAllEnvs() }
})

it('keeps meeting history available when the configured executable cannot start', async () => {
  fixture()
  const bridge = new DaemonBridge(dataDir, join(dataDir, 'missing-daemon'))
  const server = createServer(earpieceRoute(repo, bridge).handler)
  await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve))
  try {
    const address = server.address()
    if (!address || typeof address === 'string') throw new Error('missing port')
    const response = await fetch(`http://127.0.0.1:${address.port}/earpiece/overview`, {
      method: 'POST', headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ type: 'client-request', rpcId: '1', method: 'overview', payload: {} }),
    })
    expect(await response.json()).toMatchObject({ result: { ok: true, value: { ok: true, data: {
      error: expect.any(String), recorder: { source: 'app', controllable: false },
      meetings: expect.arrayContaining([expect.objectContaining({ title: '评审' })]),
    } } } })
  } finally {
    await bridge.dispose()
    await new Promise<void>(resolve => server.close(() => resolve()))
  }
})

const summaryInput = {
  day, conversationStartMs: start, title: '发布评审', summary: '确认重试方案', keyPoints: ['限制次数'],
  actionItems: [{ task: '重试测试。', segmentId: 1, timeMs: start }, { task: '旧任务' }, { task: '通知客户', owner: '小王' }],
}

it('reconciles completed and dismissed tasks across SQLite RPC and tool saves', async () => {
  fixture()
  repo.toggleTodo('a', 'ai', true)
  expect(dispatchEarpiece(repo, 'summaries/save', summaryInput)).toEqual({
    ok: true, data: { day, conversationStartMs: start, conversationEndMs: start + 3000, title: '发布评审', todoCount: 2 },
  })
  const detail = repo.readMeeting(day, start)
  expect(detail.meeting).toMatchObject({ summary: summaryInput.summary, keyPoints: ['限制次数'] })
  expect(detail.todos).toContainEqual(expect.objectContaining({ id: 'a', isDone: true, segmentId: 1, timeMs: start }))
  const task = detail.todos.find(t => t.owner === '小王')!
  expect(repo.deleteTodo(task.id, 'ai')).toBe(true)
  const tool = createEarpieceTools(repo).find(t => t.name === 'earpiece_save_summary')!
  expect(await tool.execute(summaryInput, { signal } as ToolRunContext)).toMatchObject({ ok: true, data: { todoCount: 1 } })
  expect(repo.listTodos(true).filter(t => t.source === 'ai')).toMatchObject([{ id: 'a', isDone: true }])
  const next = { ...summaryInput, conversationStartMs: start + 500000 }
  expect(repo.saveSummary(next)).toMatchObject({ conversationEndMs: start + 501000, todoCount: 3 })
  expect(repo.saveSummary({ ...next, conversationEndMs: start + 505000 })).toMatchObject({ conversationEndMs: start + 505000 })
})

it('rejects disabled, malformed and corrupt summary writes without overwriting history', async () => {
  fixture()
  const locked = new EarpieceRepository({ dataDir, allowTodoWrites: false })
  expect(() => locked.saveSummary(summaryInput)).toThrow('禁用')
  const tool = createEarpieceTools(locked).find(t => t.name === 'earpiece_save_summary')!
  expect(await tool.execute(summaryInput, { signal } as ToolRunContext)).toMatchObject({ ok: false, error: expect.stringContaining('禁用') })
  for (const invalid of [{ conversationEndMs: start - 1 }, { actionItems: [{ task: ' ' }] }, { cmd: 'stop' }]) {
    expect(dispatchEarpiece(repo, 'summaries/save', { ...summaryInput, ...invalid }).ok).toBe(false)
  }
  const db = new DatabaseSync(repo.paths.dbPath)
  try { db.exec("UPDATE conversation_summaries SET dismissedTasksJSON='broken'") } finally { db.close() }
  expect(() => repo.saveSummary(summaryInput)).toThrow('损坏')
  expect(repo.readMeeting(day, start).meeting.title).toBe('评审')
})

const standaloneScript = `#!${process.execPath}
const fs = require('node:fs')
const dir = process.env.EARPIECE_DATA_DIR
require('node:readline').createInterface({ input: process.stdin }).on('line', line => {
  const { id, cmd, day, conversationStartMs, title } = JSON.parse(line)
  if (cmd === 'shutdown') process.exit(0)
  fs.appendFileSync(dir + '/commands', line + '\\n')
  if (cmd === 'status') fs.closeSync(fs.openSync(dir + '/earpiece.sqlite3', 'a'))
  if (title === '拒绝') return console.log(JSON.stringify({ id, ok: false, error: '拒绝写入' }))
  const data = cmd === 'summary_save'
    ? { day, conversationStartMs, conversationEndMs: conversationStartMs + 100, title, todoCount: 3 }
    : { running: true, mode: 'meetingsOnly', mutedMic: false, micLevel: 0, systemLevel: 0, activeMeetingName: null,
        micPermission: 'granted', modelStatus: cmd === 'install_model' ? 'downloading' : 'missing',
        modelProgress: cmd === 'install_model' ? 0 : null, hasInputDevice: true, externalAppRunning: false }
  console.log(JSON.stringify({ id, ok: true, data }))
})
`

function commands() {
  return readFileSync(join(dataDir, 'commands'), 'utf8').trim().split('\n').map(line => JSON.parse(line))
}

async function serveRpc(bridge: DaemonBridge) {
  const server = createServer(earpieceRoute(repo, bridge).handler)
  await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve))
  const address = server.address()
  if (!address || typeof address === 'string') throw new Error('missing port')
  return {
    async request(method: string, payload: unknown) {
      const response = await fetch(`http://127.0.0.1:${address.port}/earpiece/${method}`, {
        method: 'POST', headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ type: 'client-request', rpcId: '1', method, payload }),
      })
      return (await response.json()).result.value
    },
    async close() {
      await bridge.dispose()
      await new Promise<void>(resolve => server.close(() => resolve()))
    },
  }
}

it.skipIf(process.platform === 'win32')('installs a local daemon over HTTP, forwards readiness actions and rediscovers bin', async () => {
  const download = createServer((_, res) => res.end(standaloneScript))
  await new Promise<void>(resolve => download.listen(0, '127.0.0.1', resolve))
  const address = download.address()
  if (!address || typeof address === 'string') throw new Error('missing port')
  vi.stubEnv('PATH', '')
  const bridge = new DaemonBridge(dataDir, '', `http://127.0.0.1:${address.port}/binary`)
  const rpc = await serveRpc(bridge)
  const control = (payload: unknown) => rpc.request('recorder/control', payload)
  try {
    expect(bridge.hasBinary).toBe(false)
    expect(await control({ action: 'install_daemon', url: 'https://example.org' })).toMatchObject({ ok: false })
    expect(await control({ action: 'install_daemon' })).toMatchObject({ ok: true, data: {
      running: true, source: 'daemon', micPermission: 'granted', hasInputDevice: true, externalAppRunning: false,
      modelStatus: 'missing', modelProgress: null,
    } })
    expect(bridge.hasBinary).toBe(true)
    expect(await control({ action: 'authorize', includeSystemAudio: true, openSettings: false })).toMatchObject({ ok: true })
    expect(await control({ action: 'install_model' })).toMatchObject({ data: { modelStatus: 'downloading', modelProgress: 0 } })
    expect(commands()).toMatchObject([{ cmd: 'status' }, { cmd: 'authorize', includeSystemAudio: true, openSettings: false }, { cmd: 'install_model' }])
  } finally {
    await rpc.close()
    await new Promise<void>(resolve => download.close(() => resolve()))
    vi.unstubAllEnvs()
  }
  vi.stubEnv('PATH', '')
  expect(new DaemonBridge(dataDir).hasBinary).toBe(true)
})

it.skipIf(process.platform === 'win32')('reads the newly created database on the first overview', async () => {
  const bin = join(dataDir, 'aearctl')
  writeFileSync(bin, standaloneScript, { mode: 0o755 })
  const rpc = await serveRpc(new DaemonBridge(dataDir, bin))
  try {
    expect(repo.paths.exists).toBe(false)
    expect(await rpc.request('overview', {})).toMatchObject({ data: {
      installed: true, dbPath: repo.paths.dbPath, recorder: { controllable: true, running: true },
    } })
  } finally { await rpc.close() }
})

it.skipIf(process.platform === 'win32')('uses the daemon as sole summary writer for RPC and tools, including rejected saves', async () => {
  fixture()
  const bin = join(dataDir, 'aearctl')
  writeFileSync(bin, standaloneScript, { mode: 0o755 })
  const bridge = new DaemonBridge(dataDir, bin)
  const rpc = await serveRpc(bridge)
  try {
    const tool = createEarpieceTools(repo, bridge).find(t => t.name === 'earpiece_save_summary')!
    const expected = { ok: true, data: { todoCount: 3, conversationEndMs: start + 100 } }
    expect(await rpc.request('summaries/save', summaryInput)).toMatchObject(expected)
    expect(await tool.execute(summaryInput, { signal } as ToolRunContext)).toMatchObject(expected)
    expect(await rpc.request('summaries/save', { ...summaryInput, title: '拒绝' })).toMatchObject({ ok: false, error: expect.stringContaining('拒绝写入') })
    expect(commands().filter(c => c.cmd === 'summary_save')).toMatchObject([summaryInput, summaryInput, { title: '拒绝' }])
    expect(repo.readMeeting(day, start).meeting.title).toBe('评审')
  } finally { await rpc.close() }
})

it.skipIf(process.platform === 'win32')('boots on plugin load by default and respects autoStartDaemon=false', async () => {
  const daemonBin = join(dataDir, 'aearctl')
  writeFileSync(daemonBin, standaloneScript, { mode: 0o755 })
  const ctx = new Context()
  ctx.provide('tools', { register: () => () => {} })
  const disabled = await ctx.plugin(plugin, { dataDir, daemonBin, autoStartDaemon: false })
  await disabled.dispose()
  expect(repo.paths.exists).toBe(false)
  const enabled = await ctx.plugin(plugin, { dataDir, daemonBin })
  try {
    await vi.waitFor(() => expect(repo.paths.exists).toBe(true))
    expect(commands()).toMatchObject([{ cmd: 'status' }])
  } finally { await enabled.dispose() }
})

it.each([['darwin', 'arm64', 'aearctl'], ['win32', 'x64', 'earpiece-daemon.exe']] as const)(
  'stages a %s platform package with the expected executable', (platform, arch, name) => {
    const bin = join(dataDir, 'input')
    const out = join(dataDir, 'package')
    writeFileSync(bin, standaloneScript)
    execFileSync(process.execPath, ['scripts/stage-platform-package.mjs', '--platform', platform, '--arch', arch, '--bin', bin, '--out', out])
    expect(JSON.parse(readFileSync(join(out, 'package.json'), 'utf8'))).toMatchObject({
      name: `@vibeinging/dsh-earpiece-${platform}-${arch}`, os: [platform], cpu: [arch], files: ['bin'],
    })
    expect(readFileSync(join(out, 'bin', name), 'utf8')).toBe(standaloneScript)
  },
)

it.skipIf(process.platform === 'win32').each(['tar.gz', 'zip'])('installs only the daemon from a nested %s archive', async suffix => {
  const name = process.platform === 'darwin' ? 'aearctl' : 'earpiece-daemon'
  const archive = 'daemon.' + suffix
  mkdirSync(join(dataDir, 'package'))
  writeFileSync(join(dataDir, 'package', name), standaloneScript)
  writeFileSync(join(dataDir, 'package', 'extra'), 'unused')
  if (suffix === 'zip') execFileSync('zip', ['-qr', archive, 'package'], { cwd: dataDir })
  else execFileSync('tar', ['-czf', archive, 'package'], { cwd: dataDir })
  const bytes = readFileSync(join(dataDir, archive))
  const server = createServer((_, res) => res.end(bytes))
  await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve))
  const bridge = new DaemonBridge(dataDir)
  try {
    const address = server.address()
    if (!address || typeof address === 'string') throw new Error('missing port')
    expect(await bridge.installDaemon(`http://127.0.0.1:${address.port}/${archive}?v=1`)).toMatchObject({ running: true })
    expect(readFileSync(join(dataDir, 'bin', name), 'utf8')).toBe(standaloneScript)
    expect(() => readFileSync(join(dataDir, 'bin', 'extra'))).toThrow()
  } finally {
    await bridge.dispose()
    await new Promise<void>(resolve => server.close(() => resolve()))
  }
})

it('splits back-to-back calls on call events, flags noise snippets, and supports summary delete and note CRUD', () => {
  const db = new DatabaseSync(repo.paths.dbPath)
  try {
    db.exec(`
      CREATE TABLE chunks(id INTEGER PRIMARY KEY, startMS INTEGER, durationMS INTEGER, day TEXT, filePath TEXT, byteCount INTEGER, deviceName TEXT, origin TEXT, audioState TEXT);
      CREATE TABLE segments(id INTEGER PRIMARY KEY, chunkID INTEGER, startMS INTEGER, endMS INTEGER, day TEXT, text TEXT, speakerID TEXT, speakerLabel TEXT, speakerSource TEXT, speakerScore REAL, mergedIntoID INTEGER, refinedText TEXT, translatedText TEXT);
      CREATE TABLE notes(id INTEGER PRIMARY KEY AUTOINCREMENT, createdMS INTEGER, day TEXT, text TEXT, conversationStartMS INTEGER);
      CREATE TABLE events(id INTEGER PRIMARY KEY AUTOINCREMENT, timeMS INTEGER, kind TEXT, message TEXT);
      CREATE TABLE conversation_summaries(day TEXT, conversationStartMS INTEGER, conversationEndMS INTEGER, title TEXT, summary TEXT, keyPointsJSON TEXT, actionItemsJSON TEXT, dismissedTasksJSON TEXT, model TEXT, updatedMS INTEGER, PRIMARY KEY(day, conversationStartMS));
      CREATE TABLE speakers(id TEXT PRIMARY KEY, name TEXT);
      CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT);
    `)
    const t0 = Date.parse(`${day}T10:00:00Z`)
    // Call 1 (chunk 1) and Call 2 (chunk 2) separated by only 60s (< 5 min) with a new call detection event.
    db.prepare('INSERT INTO chunks VALUES(?,?,?,?,?,?,?,?,?)').run(1, t0, 60_000, day, 'a.caf', 100, 'MacBook + 系统音频', 'recorded', 'kept')
    db.prepare('INSERT INTO chunks VALUES(?,?,?,?,?,?,?,?,?)').run(2, t0 + 120_000, 60_000, day, 'b.caf', 100, 'MacBook + 系统音频', 'recorded', 'kept')
    db.prepare('INSERT INTO chunks VALUES(?,?,?,?,?,?,?,?,?)').run(3, t0 + 600_000, 10_000, day, 'c.caf', 100, 'MacBook 麦克风', 'recorded', 'kept')
    db.prepare('INSERT INTO events(timeMS,kind,message) VALUES(?,?,?)').run(t0, 'recovered', '检测到「腾讯会议」通话')
    db.prepare('INSERT INTO events(timeMS,kind,message) VALUES(?,?,?)').run(t0 + 118_000, 'recovered', '检测到「微信通话」通话')
    db.prepare('INSERT INTO segments VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)').run(1, 1, t0 + 1_000, t0 + 5_000, day, '第一通会议开始讨论方案', 'spk_self', '我', 'auto', null, null, null, null)
    db.prepare('INSERT INTO segments VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)').run(2, 1, t0 + 10_000, t0 + 15_000, day, '好的第一通先到这里', null, '对方', 'auto', null, null, null, null)
    db.prepare('INSERT INTO segments VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)').run(3, 2, t0 + 120_000, t0 + 125_000, day, '第二通微信通话接通了', 'spk_self', '我', 'auto', null, null, null, null)
    db.prepare('INSERT INTO segments VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)').run(4, 2, t0 + 130_000, t0 + 135_000, day, '说一下上线时间', null, '对方', 'auto', null, null, null, null)
    // Short ambient noise snippet (1 sentence, < 25 chars).
    db.prepare('INSERT INTO segments VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)').run(5, 3, t0 + 601_000, t0 + 603_000, day, '嗯嗯好的', null, null, 'auto', null, null, null, null)
  } finally { db.close() }

  const list = repo.listMeetings({ day })
  expect(list).toHaveLength(3)
  expect(list.filter(m => !m.isNoiseSnippet)).toHaveLength(2)
  expect(list.filter(m => m.isNoiseSnippet)).toHaveLength(1)

  const call2 = list.find(m => m.conversationStartMs === Date.parse(`${day}T10:00:00Z`) + 120_000)!
  const noteRes = dispatchEarpiece(repo, 'notes/add', { text: '重点校准词：Mako', day, conversationStartMs: call2.conversationStartMs })
  expect(noteRes).toMatchObject({ ok: true, data: { text: '重点校准词：Mako', day, conversationStartMs: call2.conversationStartMs } })
  const noteId = (noteRes.data as { id: number }).id
  expect(repo.readMeeting(day, call2.conversationStartMs).notes.map(n => n.text)).toContain('重点校准词：Mako')
  expect(dispatchEarpiece(repo, 'notes/delete', { noteId })).toEqual({ ok: true, data: { id: noteId, deleted: true } })
  expect(repo.readMeeting(day, call2.conversationStartMs).notes).toHaveLength(0)

  repo.saveSummary({ day, conversationStartMs: call2.conversationStartMs, title: '测试纪要', summary: '### 核心结论\n- 已确认' })
  expect(dispatchEarpiece(repo, 'summaries/delete', { day, conversationStartMs: call2.conversationStartMs })).toEqual({
    ok: true, data: { day, conversationStartMs: call2.conversationStartMs, deleted: true },
  })
  expect(repo.readMeeting(day, call2.conversationStartMs).meeting.summary).toBe('')
})
