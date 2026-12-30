import type { EarpieceLiveUtterance, EarpieceTodoItem, EarpieceTranscriptSegment } from '../types.ts'
import { zh } from './locales.ts'

export interface ComposeMeetingRef {
  day: string
  conversationStartMs: number
  title: string
}

const clock = new Intl.DateTimeFormat('en-GB', { timeStyle: 'medium', hourCycle: 'h23' })

export function speakerClassKey(label: string) {
  const name = label.trim().toLowerCase()
  if (name === '我' || name === 'me' || name === 'self') return 'self'
  if (name === '对方' || name === 'peer') return 'peer'
  return 'named'
}

export function meetingRef({ title, day, conversationStartMs }: ComposeMeetingRef) {
  return `**${title}** · ${day} · \`${conversationStartMs}\``
}

function quoteLine({ startMs, speakerLabel, text, translatedText }: EarpieceTranscriptSegment | EarpieceLiveUtterance) {
  const speaker = speakerLabel ? speakerLabel + '：' : ''
  const speech = `[${clock.format(startMs)}] ${speaker}${text}`
  return '> ' + [speech, translatedText].filter(Boolean).join('  \n').replace(/\r?\n/g, '\n> ')
}

export function taskLine(todo: EarpieceTodoItem) {
  return `- [${todo.isDone ? 'x' : ' '}] ${todo.owner ? '**' + todo.owner + '** · ' : ''}${todo.task}`
}

export function formatMeetingPrompt(meeting: ComposeMeetingRef, instruction = zh.meetingDraft): string {
  return instruction + '\n\n' + meetingRef(meeting)
}

export function formatQuotesPrompt(meeting: ComposeMeetingRef, quotes: EarpieceTranscriptSegment[]): string {
  return [meetingRef(meeting), ...quotes.map(quoteLine)].join('\n\n')
}

export function formatTodoPrompt(todo: EarpieceTodoItem, meeting?: ComposeMeetingRef, instruction = zh.todoDraft): string {
  const { source, id, day, conversationStartMs } = todo
  const title = todo.sourceTitle || zh.navTodos
  const ref = meeting ?? (conversationStartMs !== null ? { title, day, conversationStartMs } : undefined)
  return [
    instruction,
    ref ? meetingRef(ref) : `**${title}** · ${day}`,
    taskLine(todo) + ` (\`${source}:${id}\`)`,
  ].join('\n\n')
}

export function formatLivePrompt(utterances: readonly EarpieceLiveUtterance[], instruction = zh.liveDraft): string {
  return [instruction, ...utterances.map(quoteLine)].join('\n\n')
}

type MarkdownMeeting = ComposeMeetingRef & {
  conversationEndMs: number
  summary: string
  keyPoints: readonly string[]
  speakers: readonly string[]
}

export function formatMeetingMarkdown(meeting: MarkdownMeeting, todos: readonly EarpieceTodoItem[]): string {
  const { title, day, conversationStartMs, conversationEndMs, summary, speakers, keyPoints } = meeting
  return [
    '# ' + title,
    [day, clock.format(conversationStartMs) + ' – ' + clock.format(conversationEndMs), ...speakers].join(' · '),
    summary,
    keyPoints.map(point => '- ' + point).join('\n'),
    todos.map(taskLine).join('\n'),
  ].filter(Boolean).join('\n\n')
}

export function createPromptBridge() {
  let pending: { text: string, autoSubmit: boolean } | undefined
  const listeners = new Set<() => void>()
  return {
    publishPrompt(text: string, autoSubmit = false) {
      pending = { text, autoSubmit }
      listeners.forEach(notify => notify())
    },
    subscribePrompt(notify: () => void) {
      listeners.add(notify)
      return () => { listeners.delete(notify) }
    },
    consumePrompt() {
      const prompt = pending
      pending = undefined
      return prompt
    },
  }
}
