import { useEffect, useState } from 'react'
import type { EarpieceOverviewResponse, EarpieceRecorderStatus, EarpieceTodoItem } from '../types.ts'
import type { EarpieceClient } from './rpc-client.ts'

export function useOverview(client: EarpieceClient) {
  const [data, setData] = useState<EarpieceOverviewResponse>()
  const [readError, setReadError] = useState(false)
  const [writeError, setWriteError] = useState(false)
  const [writing, setWriting] = useState(false)
  const [revision, setRevision] = useState(0)
  const refresh = () => {
    setWriteError(false)
    setRevision(value => value + 1)
  }

  useEffect(() => {
    if (writing) return
    let disposed = false
    let timer: number
    let nextOverview = 0
    async function poll() {
      if (document.hidden) return
      if (Date.now() < nextOverview) {
        const result = await client('live', {})
        if (disposed) return
        const live = result.data
        if (result.ok && live) setData(previous => previous && { ...previous, live })
        else nextOverview = 0
      } else {
        const result = await client('overview', { includeDoneTodos: true, limitMeetings: 60 })
        if (disposed) return
        const snapshot = result.data
        setReadError(!result.ok || !snapshot || !!snapshot.error)
        if (result.ok && snapshot) {
          setData(snapshot)
          nextOverview = snapshot.recorder.running || snapshot.live.isLive ? Date.now() + 15000 : 0
        } else nextOverview = 0
      }
      timer = window.setTimeout(poll, nextOverview ? 2000 : 15000)
    }
    void poll()
    document.addEventListener('visibilitychange', refresh)
    return () => {
      disposed = true
      window.clearTimeout(timer)
      document.removeEventListener('visibilitychange', refresh)
    }
  }, [client, revision, writing])

  async function write(operation: () => Promise<boolean>) {
    if (!data?.allowTodoWrites || writing) return false
    setWriting(true)
    setWriteError(false)
    const success = await operation()
    setWriteError(!success)
    if (success) refresh()
    setWriting(false)
    return success
  }

  function add(task: string) {
    return write(async () => {
      const result = await client('todos/add', { task })
      return result.ok && !!result.data
    })
  }

  function remove({ id, source }: EarpieceTodoItem) {
    return write(async () => {
      const result = await client('todos/delete', { id, source })
      return result.ok && result.data?.id === id && result.data.deleted
    })
  }

  function toggle({ id, source, isDone }: EarpieceTodoItem) {
    return write(async () => {
      const result = await client('todos/toggle', { id, source, isDone: !isDone })
      return result.ok && result.data?.id === id && result.data.updated && result.data.isDone === !isDone
    })
  }

  function updateRecorder(recorder: EarpieceRecorderStatus) {
    setData(previous => previous && { ...previous, recorder })
    refresh()
  }
  return { data, readError, writeError, writing, revision, refresh, toggle, add, remove, updateRecorder }
}
