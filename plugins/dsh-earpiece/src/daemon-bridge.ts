import { execFile, spawn } from 'node:child_process'
import { accessSync, constants, createWriteStream, statSync } from 'node:fs'
import { chmod, mkdir, mkdtemp, rename, rm, stat } from 'node:fs/promises'
import { createRequire } from 'node:module'
import { homedir } from 'node:os'
import { basename, delimiter, dirname, isAbsolute, join } from 'node:path'
import { createInterface } from 'node:readline'
import { pipeline } from 'node:stream/promises'
import { promisify } from 'node:util'
import { z } from 'zod'
import { EARPIECE_PLUGIN_ID, EARPIECE_RELEASE_URL } from './types.ts'
import type {
  EarpieceAddNoteRequest, EarpieceDeleteNoteResponse, EarpieceDeleteSummaryResponse, EarpieceNoteItem,
  EarpieceSaveSummaryRequest, EarpieceSaveSummaryResponse,
  EarpieceRecorderActionRequest, EarpieceRecorderStatus, EarpieceTodoItem, EarpieceToggleTodoRequest,
} from './types.ts'

export function passiveRecorder(installed: boolean): EarpieceRecorderStatus {
  return {
    source: installed ? 'app' : 'none', controllable: false, running: false, mode: 'meetingsOnly',
    mutedMic: false, micLevel: 0, systemLevel: 0, activeMeetingName: null,
  }
}

const exeName = process.platform === 'darwin' ? 'aearctl' : process.platform === 'win32' ? 'earpiece-daemon.exe' : 'earpiece-daemon'
const target = process.platform + '-' + process.arch

function* candidates(dataDir: string) {
  yield join(dataDir, 'bin', exeName)
  try {
    const manifest = createRequire(import.meta.url).resolve(EARPIECE_PLUGIN_ID + '-' + target + '/package.json')
    yield join(dirname(manifest), 'bin', exeName)
  } catch { /* Optional platform package. */ }
  if (!process.env.PATH?.trim()) return
  for (const dir of process.env.PATH.split(delimiter)) {
    if (isAbsolute(dir)) yield join(dir, exeName)
  }
  if (process.platform === 'darwin') {
    for (const root of ['/', homedir()]) yield join(root, 'Applications/Earpiece.app/Contents/MacOS', exeName)
  } else if (process.platform === 'win32') {
    const { LOCALAPPDATA, ProgramFiles } = process.env
    if (LOCALAPPDATA && isAbsolute(LOCALAPPDATA)) yield join(LOCALAPPDATA, 'Programs/Earpiece', exeName)
    if (ProgramFiles && isAbsolute(ProgramFiles)) yield join(ProgramFiles, 'Earpiece', exeName)
  }
}

function findDaemon(dataDir: string) {
  for (const path of candidates(dataDir)) {
    try {
      accessSync(path, constants.X_OK)
      if (statSync(path).isFile()) return path
    } catch { /* Missing or not executable. */ }
  }
}

function defaultReleaseUrl() {
  const suffix = process.platform === 'win32' ? '.zip' : '.tar.gz'
  return EARPIECE_RELEASE_URL + '/latest/download/earpiece-daemon-' + target + suffix
}

async function downloadBinary(url: URL, dir: string) {
  const zip = /\.zip$/i.test(url.pathname)
  const archive = zip || /\.tar\.gz$/i.test(url.pathname)
  const file = join(dir, archive ? 'archive' : exeName)
  const response = await fetch(url, { signal: AbortSignal.timeout(120_000) })
  if (!response.ok || !response.body) throw new Error('耳返录音服务下载失败 HTTP ' + response.status)
  await pipeline(response.body, createWriteStream(file))
  if (!archive) return file

  // Only read the selected entry to stdout. Never unpack archive paths into the data directory.
  const unzip = zip && process.platform !== 'win32'
  const command = unzip ? 'unzip' : 'tar'
  const { stdout } = await promisify(execFile)(command, [unzip ? '-Z1' : '-tf', file])
  const entries = stdout.split(/\r?\n/).filter(name => name.split('/').at(-1) === exeName)
  const entry = entries[0]
  if (entries.length !== 1 || !entry || !/^[\w./ ][\w./ -]*$/.test(entry)) throw new Error('压缩包中未找到唯一的 ' + exeName)
  const binary = join(dir, exeName)
  const child = spawn(command, [unzip ? '-p' : '-xOf', file, entry], { stdio: ['ignore', 'pipe', 'ignore'] })
  await Promise.all([
    pipeline(child.stdout, createWriteStream(binary)),
    new Promise<void>((resolve, reject) => {
      child.once('error', reject)
      child.once('close', code => code === 0 ? resolve() : reject(new Error('耳返录音服务解压失败')))
    }),
  ])
  return binary
}

const status = z.object({
  micPermission: z.enum(['granted', 'denied', 'undetermined', 'unsupported']).optional(),
  modelStatus: z.enum(['ready', 'missing', 'downloading', 'error']).optional(),
  modelProgress: z.number().nullable().optional(),
  hasInputDevice: z.boolean().optional(),
  externalAppRunning: z.boolean().optional(),
  pendingChunks: z.int().nonnegative().optional(),
  lastCallEndedAtMs: z.number().nullable().optional(),
  controllable: z.boolean().default(true),
  running: z.boolean(), mode: z.enum(['meetingsOnly', 'continuous']), mutedMic: z.boolean(),
  micLevel: z.number(), systemLevel: z.number(), activeMeetingName: z.string().nullable(),
})

function launch(bin: string, dataDir: string) {
  const args = basename(bin) === 'aearctl' ? ['daemon', '--data-dir', dataDir] : ['--data-dir', dataDir]
  const child = spawn(bin, args, {
    env: { ...process.env, EARPIECE_DATA_DIR: dataDir }, windowsHide: true, stdio: ['pipe', 'pipe', 'ignore'],
  })
  const lines = createInterface({ input: child.stdout })
  const closed = new Promise<void>(resolve => child.once('close', () => resolve()))
  return { child, lines, closed }
}

export interface TodoAdd {
  task: string
  owner?: string | undefined
  day?: string | undefined
  sourceTitle?: string | null | undefined
  conversationStartMs?: number | null | undefined
}

const addedTodo = z.object({
  id: z.string(), source: z.literal('manual'), task: z.string(), owner: z.string(), day: z.string(),
  isDone: z.boolean(), timeMs: z.number().nullable(), segmentId: z.number().nullable(),
  conversationStartMs: z.number().nullable(), sourceTitle: z.string().nullable(),
})

export class DaemonBridge {
  private readonly explicitBin: string | undefined
  private bin: string | undefined
  private process: ReturnType<typeof launch> | undefined
  private sequence = 0
  private disposed = false
  private queue = Promise.resolve()

  constructor(private readonly dataDir: string, daemonBin?: string, private readonly downloadUrl?: string) {
    this.explicitBin = daemonBin?.trim() || undefined
    this.bin = this.explicitBin || findDaemon(dataDir)
  }

  private resolveBin() {
    if (!this.bin && !this.explicitBin) this.bin = findDaemon(this.dataDir)
    return this.bin
  }

  get hasBinary() { return !!this.resolveBin() }

  private connect() {
    const bin = this.resolveBin()
    if (!bin) throw new Error('未找到 aearctl 或 earpiece-daemon，无法控制录音')
    const proc = launch(bin, this.dataDir)
    this.process = proc
    const disconnect = () => {
      if (this.process === proc) this.process = undefined
      proc.lines.close()
    }
    proc.child.once('close', disconnect)
    proc.child.on('error', disconnect)
    proc.child.stdin.on('error', () => {
      proc.child.kill()
      disconnect()
    })
    return proc
  }

  private async send(cmd: string, fields: object = {}, id = String(++this.sequence)): Promise<unknown> {
    if (this.disposed) throw new Error('耳返录音服务已关闭')
    const { child, lines } = this.process ?? this.connect()
    const line = await new Promise<string>((resolve, reject) => {
      const timer = setTimeout(() => {
        this.process = undefined
        child.kill()
        finish()
      }, cmd === 'authorize' ? 30_000 : 5000)
      function finish(value?: string) {
        clearTimeout(timer)
        lines.off('line', finish)
        lines.off('close', finish)
        if (value === undefined) reject(new Error('耳返录音服务退出或响应超时'))
        else resolve(value)
      }
      lines.once('line', finish)
      lines.once('close', finish)
      child.stdin.write(JSON.stringify({ id, cmd, ...fields }) + '\n')
    })
    const reply = JSON.parse(line)
    if (reply.id !== id || reply.ok !== true) throw new Error(reply.error || '耳返录音服务响应无效')
    return reply.data
  }

  private async recorder(cmd: string, fields = {}): Promise<EarpieceRecorderStatus> {
    const data = status.parse(await this.send(cmd, fields))
    return { ...data, source: 'daemon' } as EarpieceRecorderStatus
  }

  // Keep the status read and start/stop of a toggle together.
  private enqueue<T>(task: () => Promise<T>) {
    const result = this.queue.then(task)
    this.queue = result.then(() => {}, () => {})
    return result
  }

  getStatus(installed = false) {
    return this.resolveBin() ? this.enqueue(() => this.recorder('status')) : Promise.resolve(passiveRecorder(installed))
  }

  control(req: EarpieceRecorderActionRequest) {
    if (req.action === 'install_daemon') return this.installDaemon()
    return this.enqueue(async () => {
      const { action, ...fields } = req
      if (action === 'toggle') return this.recorder((await this.recorder('status')).running ? 'stop' : 'start')
      return this.recorder(action, fields)
    })
  }

  installDaemon(urlOverride?: string) {
    return this.enqueue(async () => {
      if (this.disposed) throw new Error('耳返录音服务已关闭')
      if (this.process) return this.recorder('status')
      const url = new URL(urlOverride || this.downloadUrl || process.env.EARPIECE_DAEMON_URL || defaultReleaseUrl())
      if (url.protocol !== 'https:' && !(url.protocol === 'http:' && ['127.0.0.1', 'localhost', '[::1]'].includes(url.hostname))) {
        throw new Error('耳返录音服务下载地址必须使用 HTTPS 或本机 HTTP')
      }
      const dir = join(this.dataDir, 'bin')
      await mkdir(dir, { recursive: true })
      const temp = await mkdtemp(join(dir, '.install-'))
      try {
        const file = await downloadBinary(url, temp)
        if (!(await stat(file)).size) throw new Error('耳返录音服务文件为空')
        await chmod(file, 0o755)
        const path = join(dir, exeName)
        await rename(file, path)
        this.bin = path
      } finally { await rm(temp, { recursive: true, force: true }) }
      return this.recorder('status')
    })
  }

  summarySave(input: EarpieceSaveSummaryRequest): Promise<EarpieceSaveSummaryResponse> {
    return this.enqueue(async () => z.object({
      day: z.literal(input.day), conversationStartMs: z.literal(input.conversationStartMs),
      conversationEndMs: z.int(), title: z.string(), todoCount: z.int().nonnegative(),
    }).parse(await this.send('summary_save', input)))
  }

  summaryDelete(day: string, conversationStartMs: number): Promise<EarpieceDeleteSummaryResponse> {
    return this.enqueue(async () => z.object({
      day: z.literal(day), conversationStartMs: z.literal(conversationStartMs), deleted: z.boolean(),
    }).parse(await this.send('summary_delete', { day, conversationStartMs })))
  }

  noteAdd(input: EarpieceAddNoteRequest): Promise<EarpieceNoteItem> {
    return this.enqueue(async () => z.object({
      id: z.int(), day: z.string(), createdMs: z.int(), text: z.string(),
      conversationStartMs: z.int().nullable(),
    }).parse(await this.send('note_add', input)))
  }

  noteDelete(noteId: number): Promise<EarpieceDeleteNoteResponse> {
    return this.enqueue(async () => z.object({
      id: z.literal(noteId), deleted: z.boolean(),
    }).parse(await this.send('note_delete', { noteId })))
  }

  // Serialized requests let the flat protocol reuse the todo id for correlation.
  todoToggle({ id, source, isDone }: EarpieceToggleTodoRequest) {
    return this.enqueue(async () => z.object({
      id: z.literal(id), updated: z.boolean(), isDone: z.literal(isDone),
    }).parse(await this.send('todo_toggle', { source, isDone }, id)))
  }

  todoAdd(input: TodoAdd): Promise<EarpieceTodoItem> {
    return this.enqueue(async () => addedTodo.parse(await this.send('todo_add', input)))
  }

  todoDelete({ id, source }: Pick<EarpieceTodoItem, 'id' | 'source'>) {
    return this.enqueue(async () => z.object({
      id: z.literal(id), deleted: z.boolean(),
    }).parse(await this.send('todo_delete', { source }, id)))
  }

  async dispose() {
    this.disposed = true
    if (!this.process) return
    const { child, closed } = this.process
    this.process = undefined
    child.stdin.end(JSON.stringify({ id: String(++this.sequence), cmd: 'shutdown' }) + '\n')
    const timer = setTimeout(() => child.kill(), 2000)
    await closed
    clearTimeout(timer)
  }
}
