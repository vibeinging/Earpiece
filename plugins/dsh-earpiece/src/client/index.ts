import { createElement, useEffect, type ComponentType, type ReactNode } from 'react'
import type { Context } from '@deepseek-ai/cordis'
import type {} from '@deepseek-ai/dsh-client-connection/client'
import type {} from '@deepseek-ai/dsh-client-locale/client'
import type {} from '@deepseek-ai/dsh-client-ui-slots'
import { EarpieceWorkbench, type EarpieceWorkbenchProps } from './EarpieceWorkbench.tsx'
import { EarpieceNavIcon } from './EarpieceFooterAction.tsx'
import { createPromptBridge } from './compose.ts'
import { zh, en, type EarpieceKey } from './locales.ts'
import { createEarpieceClient } from './rpc-client.ts'

export const EARPIECE_PANEL_ID = 'earpiece'
export const EARPIECE_CHAT_SLOT = 'earpiece.chat.conversation'
export const inject = ['slots', 'locale']

type Selector<T> = <R>(select: (state: T) => R) => R
interface PanelProps {
  sessionId: string
  useSession: Selector<{ blank: boolean, awaitingFirstTurn: boolean, running: boolean, promptAttempted: boolean, openState: string }>
  useConversation: Selector<{ activeTargets: ReadonlySet<unknown> }>
  useSessions: Selector<{ byId: Record<string, { blank: boolean }> }>
  inputActions?: { setDraft(text: string): void, submit?(): void }
  renderFactorySlot(name: string, props: { variant: 'embedded', phase: string, hero: boolean },
    options: { slots: { views: typeof FixedChatConversationView } }): ReactNode
}

function FixedChatConversationView(props: { renderSlot(name: string, props: { view: string }): ReactNode }) {
  return props.renderSlot('conversation.session', { view: 'chat' })
}

interface Slots {
  inject(name: string, callback: () => () => void): () => void
  register<P>(seat: { name: string, locale: string, id?: string, key?: string, order?: number,
    label?: () => string, children?: Record<string, { kind: 'single', scope: 'session' }> }, component: ComponentType<P>): () => void
}

export function apply(ctx: Context & { slots: Slots }): void {
  ctx.effect(() => ctx.locale.register('earpiece', { zh, en }), 'earpiece: dictionaries')
  const client = createEarpieceClient(ctx.get('connection'))
  const { publishPrompt, subscribePrompt, consumePrompt } = createPromptBridge()
  // Host declarations merge a different sessions service into Cordis Context.
  const services = ctx as unknown as { get<K extends 'sessions' | 'uiWorkspace'>(key: K): EarpieceWorkbenchProps[K] }

  function EmbeddedConversationPanel({ sessionId, useSession, useConversation, useSessions, inputActions, renderFactorySlot }: PanelProps) {
    const session = useSession(value => value)
    const conversation = useConversation(value => value)
    const active = conversation.activeTargets.size > 0 || (!session.blank && !session.awaitingFirstTurn) || session.running
    const blank = !active && !session.promptAttempted
    const summaryBlank = useSessions(state => state.byId[sessionId]?.blank)
    const settling = blank && session.openState === 'loading' && summaryBlank !== true
    const hero = blank && (session.openState === 'open' || summaryBlank === true)
    const phase = settling ? 'settling' : hero ? 'hero' : 'active'

    useEffect(() => {
      if (!inputActions) return
      function receive() {
        const prompt = consumePrompt()
        if (!prompt) return
        inputActions?.setDraft(prompt.text)
        if (prompt.autoSubmit) inputActions?.submit?.()
      }
      receive()
      return subscribePrompt(receive)
    }, [sessionId, inputActions])
    return renderFactorySlot('conversation.content', { variant: 'embedded', phase, hero }, {
      slots: { views: FixedChatConversationView },
    })
  }

  function Main(props: EarpieceWorkbenchProps) {
    useEffect(() => () => { consumePrompt() }, [])
    return createElement(EarpieceWorkbench, { ...props, client, publishPrompt, clearPendingPrompt: consumePrompt,
      sessions: services.get('sessions'), uiWorkspace: services.get('uiWorkspace') })
  }

  const slots: Slots = ctx.slots
  function register<P>(seat: Parameters<Slots['register']>[0], component: ComponentType<P>) {
    ctx.effect(() => slots.inject(seat.name, () => slots.register(seat, component)), 'earpiece: ' + seat.name)
  }
  register({ name: 'sidebar.panellist', id: EARPIECE_PANEL_ID, order: 15, locale: 'earpiece',
    label: () => ctx.locale.bind('earpiece')('title') }, EarpieceNavIcon)
  register({ name: 'main', key: EARPIECE_PANEL_ID, locale: 'earpiece',
    children: { [EARPIECE_CHAT_SLOT]: { kind: 'single', scope: 'session' } } }, Main)
  register({ name: EARPIECE_CHAT_SLOT, locale: 'earpiece' }, EmbeddedConversationPanel)
}

declare module '@deepseek-ai/dsh-client-ui-slots' {
  interface LocaleNamespaceMap {
    earpiece: EarpieceKey
  }
}
