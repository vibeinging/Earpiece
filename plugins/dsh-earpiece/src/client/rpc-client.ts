import { EARPIECE_RPC_CHANNEL } from '../types.ts'
import type {
  EarpieceAddNoteRequest, EarpieceAddTodoRequest, EarpieceDeleteNoteRequest, EarpieceDeleteNoteResponse,
  EarpieceDeleteSummaryRequest, EarpieceDeleteSummaryResponse, EarpieceDeleteTodoRequest, EarpieceDeleteTodoResponse,
  EarpieceLiveSnapshot, EarpieceMeetingDetail, EarpieceNoteItem, EarpieceOverviewResponse,
  EarpieceRecorderActionRequest, EarpieceRecorderStatus,
  EarpieceRpcResult, EarpieceSearchHit, EarpieceSearchRequest, EarpieceTodoItem,
  EarpieceToggleTodoRequest, EarpieceToggleTodoResponse,
} from '../types.ts'

interface Methods {
  overview: [{ limitMeetings?: number, includeDoneTodos?: boolean }, EarpieceOverviewResponse]
  meeting: [{ day: string, conversationStartMs: number, maxChars?: number }, EarpieceMeetingDetail]
  live: [{ minutes?: number, limit?: number }, EarpieceLiveSnapshot]
  search: [EarpieceSearchRequest, EarpieceSearchHit[] | string[]]
  'recorder/control': [EarpieceRecorderActionRequest, EarpieceRecorderStatus]
  'summaries/delete': [EarpieceDeleteSummaryRequest, EarpieceDeleteSummaryResponse]
  'notes/add': [EarpieceAddNoteRequest, EarpieceNoteItem]
  'notes/delete': [EarpieceDeleteNoteRequest, EarpieceDeleteNoteResponse]
  'todos/toggle': [EarpieceToggleTodoRequest, EarpieceToggleTodoResponse]
  'todos/add': [EarpieceAddTodoRequest, EarpieceTodoItem]
  'todos/delete': [EarpieceDeleteTodoRequest, EarpieceDeleteTodoResponse]
}

export type EarpieceClient = <K extends keyof Methods>(
  endpoint: K, payload: Methods[K][0],
) => Promise<EarpieceRpcResult<Methods[K][1]>>

interface ClientRpc {
  call(channel: string, endpoint: string, payload: unknown): Promise<unknown>
}

// Host and browser augment the same Cordis service name with different interfaces.
function hasClientRpc(connection: unknown): connection is { rpc: ClientRpc } {
  if (!connection || typeof connection !== 'object' || !('rpc' in connection)) return false
  const rpc = connection.rpc
  return !!rpc && typeof rpc === 'object' && 'call' in rpc && typeof rpc.call === 'function'
}

async function post(endpoint: string, payload: unknown): Promise<unknown> {
  const rpcId = crypto.randomUUID()
  const response = await fetch(EARPIECE_RPC_CHANNEL + '/' + endpoint, {
    method: 'POST',
    mode: 'same-origin',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ type: 'client-request', rpcId, method: endpoint, payload }),
    signal: AbortSignal.timeout(15000),
  })
  if (!response.ok) throw new Error('HTTP ' + response.status)
  const body = await response.json()
  if (body?.type !== 'server-response') return body
  if (body.rpcId !== rpcId) throw new Error('RPC ID mismatch')
  return body.result
}

// DSH wraps the endpoint result in { ok, value }. Older hosts return it directly.
function decode<T>(result: unknown): EarpieceRpcResult<T> {
  if (result && typeof result === 'object' && 'ok' in result) {
    if (result.ok === false && 'error' in result) {
      const error = result.error
      if (typeof error === 'string') return { ok: false, error }
      if (error && typeof error === 'object' && 'message' in error) {
        return { ok: false, error: String(error.message) }
      }
    }
    if (result.ok === true) {
      if ('value' in result) {
        const value = result.value
        return value && typeof value === 'object' && 'ok' in value
          ? decode<T>(value) : { ok: true, data: value as T }
      }
      if ('data' in result) return { ok: true, data: result.data as T }
    }
  }
  return { ok: false }
}

export function createEarpieceClient(connection?: unknown): EarpieceClient {
  return async (endpoint, payload) => {
    try {
      // Never replay a failed write via the other transport.
      return decode(hasClientRpc(connection)
        ? await connection.rpc.call(EARPIECE_RPC_CHANNEL, endpoint, payload)
        : await post(endpoint, payload))
    } catch (error) {
      return { ok: false, error: String(error) }
    }
  }
}
