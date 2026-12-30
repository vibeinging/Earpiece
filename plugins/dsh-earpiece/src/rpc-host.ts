import { execFile } from 'node:child_process'
import { mkdir, open, stat } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { pipeline } from 'node:stream/promises'
import { promisify } from 'node:util'
import type { IncomingMessage, ServerResponse } from 'node:http'
import type { Context } from '@deepseek-ai/cordis'
import type { ConnectionRpcResult } from '@deepseek-ai/dsh-client-connection/client'
import type { WebRoute, WebServer } from '@deepseek-ai/dsh-host-webserver'
import { z } from 'zod'
import { saveSummarySchema, todoWriter } from './tools.ts'
import type { EarpieceRecorderActionRequest, EarpieceSearchRequest } from './types.ts'
import type { DaemonBridge } from './daemon-bridge.ts'
import type { EarpieceRepository } from './earpiece-db.ts'
import { EARPIECE_RPC_CHANNEL as channel, type EarpieceOverviewResponse, type EarpieceRpcResult } from './types.ts'

// Importing the Host entry augments Cordis Context.connection globally and breaks
// the browser build. Keep just the Host registration signature at this boundary.
type Handler = (endpoint: string, payload: unknown, signal: AbortSignal) => Promise<ConnectionRpcResult<unknown>>
interface HostConnectionHandle {
  rpc?: { handle(channel: string, handler: Handler): () => Promise<void> }
}

const positive = z.int().positive()
const overview = z.object({ limitMeetings: positive, includeDoneTodos: z.boolean() }).partial()
const meeting = z.object({ day: z.iso.date(), conversationStartMs: z.int().nonnegative(), maxChars: positive.optional() })
const live = z.object({ minutes: positive, limit: positive }).partial()
const searchSchema = z.strictObject({
  query: z.string().optional(), speaker: z.string().optional(), days: positive.optional(), limit: positive.optional(),
})
const addTodoSchema = z.strictObject({
  task: z.string().min(1), owner: z.string().optional(), day: z.iso.date().optional(),
  conversationStartMs: z.int().nonnegative().optional(), sourceTitle: z.string().optional(),
})
const deleteTodoSchema = z.strictObject({ id: z.string().min(1), source: z.enum(['manual', 'ai']) })
const toggle = z.strictObject({ id: z.string().min(1), source: z.enum(['manual', 'ai']), isDone: z.boolean() })
const deleteSummarySchema = z.strictObject({ day: z.iso.date(), conversationStartMs: z.int().nonnegative() })
const addNoteSchema = z.strictObject({
  text: z.string().trim().min(1), day: z.iso.date().optional(), conversationStartMs: z.int().nonnegative().nullish(),
})
const deleteNoteSchema = z.strictObject({ noteId: z.int().positive() })
const recorderAction = z.union([
  z.strictObject({ action: z.enum(['toggle', 'start', 'stop', 'install_model', 'install_daemon']) }),
  z.strictObject({
    action: z.literal('authorize'), includeSystemAudio: z.boolean().optional(), openSettings: z.boolean().optional(),
  }),
  z.strictObject({ action: z.literal('set_mode'), mode: z.enum(['meetingsOnly', 'continuous']) }),
  z.strictObject({ action: z.literal('set_mute_mic'), muted: z.boolean() }),
])
const envelope = z.strictObject({
  type: z.literal('client-request'), rpcId: z.string().min(1), method: z.string(), payload: z.record(z.string(), z.unknown()),
})

export function dispatchEarpiece(repo: EarpieceRepository, endpoint: string, payload: unknown): EarpieceRpcResult<unknown> {
  try {
    switch (endpoint) {
      case 'overview': {
        const { limitMeetings, includeDoneTodos } = overview.parse(payload)
        return { ok: true, data: repo.getOverview({ limitMeetings: limitMeetings ?? 60, includeDoneTodos: includeDoneTodos ?? false }) }
      }
      case 'meeting': {
        const { day, conversationStartMs, maxChars } = meeting.parse(payload)
        return { ok: true, data: repo.readMeeting(day, conversationStartMs, maxChars) }
      }
      case 'live': {
        const { minutes, limit } = live.parse(payload)
        return { ok: true, data: repo.readLiveTranscript(minutes, limit) }
      }
      case 'search': {
        const a = searchSchema.parse(payload) as EarpieceSearchRequest
        return { ok: true, data: repo.search(a.query, a) }
      }
      case 'summaries/save':
        return { ok: true, data: repo.saveSummary(saveSummarySchema.parse(payload)) }
      case 'summaries/delete': {
        const a = deleteSummarySchema.parse(payload)
        return { ok: true, data: repo.deleteSummary(a.day, a.conversationStartMs) }
      }
      case 'notes/add': {
        const a = addNoteSchema.parse(payload)
        return { ok: true, data: repo.addNote(a.text, a.day, a.conversationStartMs) }
      }
      case 'notes/delete': {
        const { noteId } = deleteNoteSchema.parse(payload)
        return { ok: true, data: repo.deleteNote(noteId) }
      }
      case 'todos/add': {
        const a = addTodoSchema.parse(payload)
        return { ok: true, data: repo.addManualTodo(a.task, a.owner, a.day, a.conversationStartMs, a.sourceTitle) }
      }
      case 'todos/delete': {
        const { id, source } = deleteTodoSchema.parse(payload)
        return { ok: true, data: { id, deleted: repo.deleteTodo(id, source) } }
      }
      case 'todos/toggle': {
        const { id, source, isDone } = toggle.parse(payload)
        return { ok: true, data: repo.toggleTodo(id, source, isDone) }
      }
      default: return { ok: false, error: '未知耳返接口' }
    }
  } catch (error) {
    return { ok: false, error: error instanceof z.ZodError ? '耳返请求参数无效' : String(error) }
  }
}

async function request(repo: EarpieceRepository, bridge: DaemonBridge | undefined, method: string, payload: unknown): Promise<EarpieceRpcResult<unknown>> {
  if (bridge) {
    try {
      switch (method) {
        case 'summaries/save': {
          const input = saveSummarySchema.parse(payload)
          const writer = await todoWriter(repo, bridge)
          return { ok: true, data: await writer.summarySave(input) }
        }
        case 'summaries/delete': {
          const a = deleteSummarySchema.parse(payload)
          const writer = await todoWriter(repo, bridge)
          return { ok: true, data: await writer.summaryDelete(a.day, a.conversationStartMs) }
        }
        case 'notes/add': {
          const a = addNoteSchema.parse(payload)
          const writer = await todoWriter(repo, bridge)
          return { ok: true, data: await writer.noteAdd(a) }
        }
        case 'notes/delete': {
          const { noteId } = deleteNoteSchema.parse(payload)
          const writer = await todoWriter(repo, bridge)
          return { ok: true, data: await writer.noteDelete(noteId) }
        }
        case 'todos/add': {
          const input = addTodoSchema.parse(payload)
          const writer = await todoWriter(repo, bridge)
          return { ok: true, data: await writer.todoAdd(input) }
        }
        case 'todos/delete': {
          const input = deleteTodoSchema.parse(payload)
          const writer = await todoWriter(repo, bridge)
          return { ok: true, data: await writer.todoDelete(input) }
        }
        case 'todos/toggle': {
          const input = toggle.parse(payload)
          const writer = await todoWriter(repo, bridge)
          return { ok: true, data: await writer.todoToggle(input) }
        }
      }
    } catch (error) {
      return { ok: false, error: error instanceof z.ZodError ? '耳返请求参数无效' : String(error) }
    }
  }
  if (method === 'recorder/control') {
    const input = recorderAction.safeParse(payload)
    if (!input.success) return { ok: false, error: '耳返请求参数无效' }
    if (!bridge) return { ok: false, error: '未启用耳返录音服务' }
    try {
      return { ok: true, data: await bridge.control(input.data as EarpieceRecorderActionRequest) }
    } catch (error) { return { ok: false, error: String(error) } }
  }
  if (method !== 'overview' || !bridge?.hasBinary) return dispatchEarpiece(repo, method, payload)
  // The daemon may create the database on its first status request.
  let recorder
  let error
  try { recorder = await bridge.getStatus(repo.paths.exists) }
  catch (cause) { error = String(cause) }
  const result = dispatchEarpiece(repo, method, payload)
  if (!result.ok) return result
  const data = result.data as EarpieceOverviewResponse
  if (!recorder) return { ok: true, data: { ...data, error } }
  return { ok: true, data: { ...data, recorder, installed: data.installed || recorder.controllable } }
}

function trusted(req: IncomingMessage) {
  const remote = req.socket.remoteAddress?.replace(/^::ffff:/, '')
  if (remote !== '::1' && !remote?.startsWith('127.')) return false
  const { host, origin, 'sec-fetch-site': site } = req.headers
  if (!host || (site && site !== 'same-origin' && site !== 'none')) return false
  if (!/^(localhost|127(?:\.\d{1,3}){3}|\[::1\])(:\d+)?$/i.test(host)) return false
  const scheme = 'encrypted' in req.socket && req.socket.encrypted ? 'https' : 'http'
  try {
    return origin === undefined || origin === new URL(`${scheme}://${host}`).origin
  } catch { return false }
}

function reply(res: ServerResponse, status: number, body: unknown) {
  res.writeHead(status, { 'content-type': 'application/json', 'cache-control': 'no-store' })
  res.end(JSON.stringify(body))
}

function byteRange(header: string, size: number) {
  const match = /^bytes=(\d*)-(\d*)$/i.exec(header)
  if (!match || (!match[1] && !match[2])) return null
  const start = match[1] ? Number(match[1]) : Math.max(0, size - Number(match[2]))
  const end = match[1] && match[2] ? Math.min(size - 1, Number(match[2])) : size - 1
  return start <= end ? { start, end } : null
}

const execFileAsync = promisify(execFile)

async function playableAudio(id: number, audio: { filePath: string; contentType: string }) {
  if (audio.contentType !== 'audio/x-caf' || process.platform !== 'darwin') return audio
  const info = await stat(audio.filePath)
  const dir = join(tmpdir(), 'dsh-earpiece-audio')
  await mkdir(dir, { recursive: true })
  const out = join(dir, `chunk-${id}-${Math.trunc(info.mtimeMs)}.m4a`)
  try { await stat(out) } catch {
    await execFileAsync('/usr/bin/afconvert', ['-f', 'm4af', '-d', 'aac', audio.filePath, out])
  }
  return { filePath: out, contentType: 'audio/mp4' }
}

async function serveAudio(repo: EarpieceRepository, id: number, req: IncomingMessage, res: ServerResponse) {
  try {
    const raw = repo.getChunkAudioPath(id)
    if (!raw) return reply(res, 404, { ok: false, error: 'not found' })
    const audio = await playableAudio(id, raw)
    const file = await open(audio.filePath, 'r')
    try {
      const { size } = await file.stat()
      const header = req.headers.range
      const range = header === undefined ? undefined : byteRange(header, size)
      res.setHeader('Accept-Ranges', 'bytes')
      res.setHeader('Cache-Control', 'no-store')
      if (range === null) {
        res.writeHead(416, { 'Content-Range': `bytes */${size}` })
        return void res.end()
      }
      if (range) res.setHeader('Content-Range', `bytes ${range.start}-${range.end}/${size}`)
      res.writeHead(range ? 206 : 200, {
        'Content-Type': audio.contentType, 'Content-Length': range ? range.end - range.start + 1 : size,
      })
      await pipeline(file.createReadStream(range), res)
    } finally { await file.close() }
  } catch {
    if (res.headersSent) res.destroy()
    else reply(res, 404, { ok: false, error: 'not found' })
  }
}

export function earpieceRoute(repo: EarpieceRepository, bridge?: DaemonBridge): WebRoute {
  return {
    kind: 'prefix', path: channel,
    async handler(req, res) {
      if (!trusted(req)) return reply(res, 403, { ok: false, error: 'forbidden' })
      const path = req.url?.split('?')[0] ?? ''
      const audio = /^\/earpiece\/audio\/([1-9]\d*)$/.exec(path)
      if (req.method === 'GET' && audio) return serveAudio(repo, Number(audio[1]), req, res)
      const method = path.slice(channel.length + 1)
      if (!path.startsWith(channel + '/') || !['overview', 'meeting', 'live', 'search', 'todos/toggle', 'todos/add', 'todos/delete', 'summaries/save', 'summaries/delete', 'notes/add', 'notes/delete', 'recorder/control'].includes(method) ||
          req.method !== 'POST' || req.headers['content-type']?.split(';')[0]?.trim().toLowerCase() !== 'application/json') {
        return reply(res, 404, { ok: false, error: 'not found' })
      }
      const maxBytes = 65536
      let size = 0
      const chunks: Buffer[] = []
      try {
        if (Number(req.headers['content-length']) > maxBytes) throw new Error()
        for await (const chunk of req) {
          const bytes = Buffer.from(chunk)
          size += bytes.length
          if (size > maxBytes) throw new Error()
          chunks.push(bytes)
        }
        const body = envelope.parse(JSON.parse(Buffer.concat(chunks).toString('utf8')))
        if (body.method !== method) throw new Error()
        const result = await request(repo, bridge, method, body.payload)
        reply(res, 200, { type: 'server-response', rpcId: body.rpcId, result: { ok: true, value: result } })
      } catch {
        reply(res, 400, { ok: false, error: 'invalid RPC request' })
      }
    },
  }
}

export function registerEarpieceRpc(ctx: Context, repo: EarpieceRepository, bridge?: DaemonBridge) {
  let web: WebServer | undefined
  let unregister: (() => void) | undefined
  let native = false

  function unregisterWeb() {
    unregister?.()
    unregister = undefined
  }

  function registerWeb() {
    if (!web || unregister) return
    const route = earpieceRoute(repo, bridge)
    unregister = web.register(native ? { ...route, path: channel + '/audio' } : route)
  }

  // Both carriers own the same URL prefix. Cordis may load and unload them independently.
  ctx.inject(['connection'], child => {
    const rpc = (child.get('connection') as unknown as HostConnectionHandle | undefined)?.rpc
    if (typeof rpc?.handle !== 'function') return
    child.effect(() => {
      unregisterWeb()
      native = true
      let dispose: () => Promise<void>
      try {
        dispose = rpc.handle(channel, async (endpoint, payload, signal) => {
          signal.throwIfAborted()
          return { ok: true, value: await request(repo, bridge, endpoint, payload) }
        })
      } catch (error) {
        native = false
        registerWeb()
        throw error
      }
      registerWeb()
      return async () => {
        await dispose()
        unregisterWeb()
        native = false
        registerWeb()
      }
    })
  })
  ctx.inject(['webServer'], child => {
    child.effect(() => {
      web = child.get('webServer')
      registerWeb()
      return () => {
        web = undefined
        unregisterWeb()
      }
    })
  })
}
