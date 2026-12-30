import type { Context } from '@deepseek-ai/cordis'
import type { SystemPrompt } from '@deepseek-ai/dsh-system-prompt'
import z from '@deepseek-ai/schemastery'
import { DaemonBridge } from './daemon-bridge.ts'
import { EarpieceRepository, type RepositoryOptions } from './earpiece-db.ts'
import { registerEarpieceRpc } from './rpc-host.ts'
import { createEarpieceTools, safety } from './tools.ts'

export * from './types.ts'
export * from './earpiece-db.ts'
export { resolveEarpiecePaths } from './paths.ts'
export const name = 'earpiece'
export const inject = ['tools']

export interface Config extends RepositoryOptions {
  daemonBin?: string
  daemonDownloadUrl?: string
  autoStartDaemon?: boolean
  injectSystemPromptContext?: boolean
}

export const Config: z<Config> = z.object({
  daemonBin: z.string().default(''),
  daemonDownloadUrl: z.string().default(''),
  autoStartDaemon: z.boolean().default(true),
  dataDir: z.string().default(''),
  liveFreshMinutes: z.number().min(1).default(15),
  maxTranscriptChars: z.number().min(1).default(16000),
  allowTodoWrites: z.boolean().default(true),
  injectSystemPromptContext: z.boolean().default(true),
})

export function apply(ctx: Context, config: Config = {}) {
  const repo = new EarpieceRepository(config)
  const daemonBridge = new DaemonBridge(repo.paths.dataDir, config.daemonBin, config.daemonDownloadUrl)
  ctx.effect(() => {
    if (config.autoStartDaemon !== false && daemonBridge.hasBinary) {
      void daemonBridge.getStatus(repo.paths.exists).catch(() => {})
    }
    return () => daemonBridge.dispose()
  })
  const tools = createEarpieceTools(repo, daemonBridge)
  for (const tool of tools) ctx.effect(() => ctx.tools.register(tool))
  registerEarpieceRpc(ctx, repo, daemonBridge)
  if (config.injectSystemPromptContext !== false) {
    ctx.inject(['systemPrompt'], (child: Context & { systemPrompt: SystemPrompt }) => {
      child.effect(() => child.systemPrompt.context({
        name: 'earpiece:status', order: 126,
        text: () => {
          const { installed, isLive } = repo.status()
          return `耳返：${isLive ? '正在开会' : installed ? '已就绪' : '未检测到本地库'}。实时、列表、详情、搜索、待办、保存纪要依次使用 ${tools.map(t => t.name).join('、')}。${safety}`
        },
      }))
    })
  }
}
