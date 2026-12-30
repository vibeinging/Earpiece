import { useState } from 'react'
import type { EarpieceRecorderActionRequest, EarpieceOverviewResponse, EarpieceRecorderStatus } from '../types.ts'
import type { EarpieceKey } from './locales.ts'
import type { EarpieceClient } from './rpc-client.ts'
import css from './EarpieceStudio.module.css'

export interface EarpieceRecorderBarProps {
  t: (key: EarpieceKey) => string
  client: EarpieceClient
  data: EarpieceOverviewResponse | undefined
  updateRecorder: (status: EarpieceRecorderStatus) => void
}

export function useRecorderControl({ t, client, updateRecorder }: Omit<EarpieceRecorderBarProps, 'data'>) {
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState('')

  async function control(request: EarpieceRecorderActionRequest) {
    setBusy(true)
    setError('')
    try {
      const result = await client('recorder/control', request)
      if (result.ok && result.data) updateRecorder(result.data)
      else setError(result.error || t('controlError'))
    } catch {
      setError(t('controlError'))
    } finally {
      setBusy(false)
    }
  }

  return { busy, error, control }
}

export function EarpieceRecorderBar({ t, client, data, updateRecorder }: EarpieceRecorderBarProps): JSX.Element {
  const { busy, error, control } = useRecorderControl({ t, client, updateRecorder })
  const status = data?.recorder
  const inCall = status?.source === 'daemon' ? !!status.activeMeetingName : data?.live.isLive
  const appListening = !status?.running && status?.externalAppRunning
  const state = appListening ? 'standbyListening' : !status?.running ? 'pausedListening' : inCall ? 'inCallNow'
    : status.mode === 'continuous' ? 'recordingNow' : 'standbyListening'
  const action = status?.running ? 'stop' : 'start'
  const disabled = busy || !status?.controllable || appListening
  return <div className={css.recorderCard}>
    <span className={css.statusDot} data-state={state} />
    <div className={css.recorderStatus}>
      <strong>{t(appListening ? 'appListening' : state)}</strong>
      {status?.mutedMic && <em className={css.mutedBadge}>{t('mutedShort')}</em>}
    </div>
    <button type="button" className={css.playCircle} disabled={disabled} aria-label={t(action)} onClick={() => void control({ action })}>
      <svg aria-hidden="true" width="16" height="16" viewBox="0 0 16 16" fill="currentColor">
        <path d={status?.running ? 'M3 2h4v12H3zM9 2h4v12H9z' : 'M4 2L14 8 4 14Z'} />
      </svg>
    </button>
    {status && <div className={css.recorderControls}>
      <div className={css.modeSwitch} role="group" aria-label={t('modeGroup')}>
        {(['meetingsOnly', 'continuous'] as const).map(mode => (
          <button
            key={mode}
            type="button"
            aria-pressed={status.mode === mode}
            disabled={disabled}
            onClick={() => { if (status.mode !== mode) void control({ action: 'set_mode', mode }) }}
          >
            {t(mode)}
          </button>
        ))}
      </div>
      <button
        type="button"
        className={css.micToggle}
        aria-label={t(status.mutedMic ? 'unmute' : 'mute')}
        title={t(status.mutedMic ? 'unmute' : 'mute')}
        aria-pressed={status.mutedMic}
        disabled={disabled}
        onClick={() => void control({ action: 'set_mute_mic', muted: !status.mutedMic })}
      >
        <svg aria-hidden="true" width="14" height="14" viewBox="0 0 20 20" fill="none" stroke="currentColor" strokeWidth="1.75" strokeLinecap="round" strokeLinejoin="round">
          <rect x="7" y="2" width="6" height="10" rx="3" />
          <path d="M4 9a6 6 0 0 0 12 0M10 15v3M7 18h6" />
          {status.mutedMic && <path d="M3 3l14 14" strokeWidth="2" />}
        </svg>
      </button>
    </div>}
    {error && <span role="alert">{error}</span>}
  </div>
}

export function EarpieceNavIcon() {
  return <svg aria-hidden="true" width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.8">
    <path d="M3 16v-4a9 9 0 0 1 18 0v4"/>
    <rect x="3" y="12" width="5" height="9" rx="2"/><rect x="16" y="12" width="5" height="9" rx="2"/>
  </svg>
}
