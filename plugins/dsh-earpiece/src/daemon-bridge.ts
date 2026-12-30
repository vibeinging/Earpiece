import { spawn } from 'node:child_process'
import { accessSync, constants, statSync } from 'node:fs'
import { basename, delimiter, isAbsolute, join } from 'node:path'
import { createInterface } from 'node:readline'
import { z } from 'zod'
import type {
  EarpieceRecorderActionRequest, EarpieceRecorderStatus, EarpieceTodoItem, EarpieceToggleTodoRequest,
} from './types.ts'

export function passiveRecorder(installed: boolean): EarpieceRecorderStatus {
  return {
    source: installed ? 'app' : 'none', controllable: false, running: false, mode: 'meetingsOnly',
    mutedMic: false, micLevel: 0, systemLevel: 0, activeMeetingName: null,
  }
}

function findDaemon() {
  const name = process.platform === 'darwin' ? 'aearctl' : process.platform === 'win32' ? 'earpiece-daemon.exe' : 'earpiece-daemon'
  for (const dir of process.env.PATH?.split(delimiter) ?? []) {
    if (!isAbsolute(dir)) continue
    const path = join(dir, name)
    try {
      accessSync(path, constants.X_OK)
      if (statSync(path).isFile()) return path
    } catch { /* Not executable in this PATH entry. */ }
  }
}

const status = z.object({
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
  private readonly bin: string | undefined
  private process: ReturnType<typeof launch> | undefined
  private sequence = 0
  private disposed = false
  private queue = Promise.resolve()

  constructor(private readonly dataDir: string, daemonBin?: string) {
    this.bin = daemonBin?.trim() || findDaemon()
  }

  private connect() {
    if (!this.bin) throw new Error('未找到 aearctl 或 earpiece-daemon，无法控制录音')
    const proc = launch(this.bin, this.dataDir)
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
      }, 5000)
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
    return { ...data, source: 'daemon' }
  }

  // Keep the status read and start/stop of a toggle together.
  private enqueue<T>(task: () => Promise<T>) {
    const result = this.queue.then(task)
    this.queue = result.then(() => {}, () => {})
    return result
  }

  getStatus(installed = false) {
    return this.bin ? this.enqueue(() => this.recorder('status')) : Promise.resolve(passiveRecorder(installed))
  }

  control(req: EarpieceRecorderActionRequest) {
    return this.enqueue(async () => {
      const { action, ...fields } = req
      if (action === 'toggle') return this.recorder((await this.recorder('status')).running ? 'stop' : 'start')
      return this.recorder(action, fields)
    })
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
